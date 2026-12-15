#!/usr/bin/env python3
"""SPEC T65 / I.mem.proto: Layer 2 placement-recall prototype.

Measures labeled multi-window + single-window recall rate for the SPEC V80
batch 8 px frame-then-registration-order matching algorithm across real macOS
app quit/relaunch cycles (in a Tart macOS VM such as `aero-probe` / `mac_jr`,
over SSH, or locally).

Design invariants:
- V80: initial AX frames are captured before any WM layout mutates them; each
  app's relaunched batch is sorted by ascending nativeWindowId; Pass 1 matches
  against unconsumed saved entries within 8 px on all four components
  (|dx|, |dy|, |dw|, |dh| <= 8), breaking ties by smallest Manhattan distance
  then lowest saved index; Pass 2 assigns remaining batch windows to remaining
  unconsumed saved entries in saved array order; missing AX frames skip Pass 1.
- C38: matcher input carries ONLY {workspace, isFloating, frame} per appBundleId
  (never window titles). Window/document titles are used strictly by the harness
  oracle to score ground truth.
- Blocking pass bar: overall recall >= 80% (exits 0 iff recall >= 80%).

Examples:
  python3 script/prototype-placement-recall.py --self-test
  python3 script/prototype-placement-recall.py --vm mac_jr --trials 3 --log results.jsonl
  python3 script/prototype-placement-recall.py --vm aero-probe --trials 3 --log results.jsonl
  python3 script/prototype-placement-recall.py --local --trials 2 --log results.jsonl
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import os
import shlex
import statistics
import subprocess
import sys
import time
import unittest
from dataclasses import dataclass
from typing import Any, Optional, Sequence


# ---------------------------------------------------------------------------
# Pure V80 batch matcher (title-blind by construction — C38)
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class Frame:
    x: float
    y: float
    width: float
    height: float

    def deltas(self, other: "Frame") -> tuple[float, float, float, float]:
        return (
            abs(self.x - other.x),
            abs(self.y - other.y),
            abs(self.width - other.width),
            abs(self.height - other.height),
        )

    def within(self, other: "Frame", tolerance: float = 8.0) -> bool:
        dx, dy, dw, dh = self.deltas(other)
        return dx <= tolerance and dy <= tolerance and dw <= tolerance and dh <= tolerance

    def manhattan(self, other: "Frame") -> float:
        dx, dy, dw, dh = self.deltas(other)
        return dx + dy + dw + dh

    def to_dict(self) -> dict[str, float]:
        return {"x": self.x, "y": self.y, "width": self.width, "height": self.height}

    @staticmethod
    def from_dict(d: Optional[dict[str, Any]]) -> Optional["Frame"]:
        if d is None:
            return None
        return Frame(
            x=float(d["x"]),
            y=float(d["y"]),
            width=float(d["width"]),
            height=float(d["height"]),
        )


@dataclass(frozen=True)
class SavedEntry:
    """Layer 2 stored entry shape (I.mem.store / C38): no title field."""

    workspace: str
    is_floating: bool
    frame: Optional[Frame]


@dataclass(frozen=True)
class BatchWindow:
    """Relaunched window presented to the V80 matcher: no title field."""

    window_id: int
    frame: Optional[Frame]


@dataclass(frozen=True)
class MatchResult:
    window_id: int
    saved_index: Optional[int]
    entry: Optional[SavedEntry]
    pass_used: Optional[int]  # 1 = 8px frame match, 2 = registration order, None = unmatched
    manhattan: Optional[float]


def match_batch(
    saved_entries: Sequence[SavedEntry],
    new_windows: Sequence[BatchWindow],
    tolerance: float = 8.0,
) -> list[MatchResult]:
    """SPEC V80 batch frame-then-registration-order matcher.

    1. Sort `new_windows` by ascending `window_id` (nativeWindowId).
    2. Pass 1: for each window with a non-None frame, match against unconsumed
       saved entries within `tolerance` px on all 4 components, breaking ties
       by smallest Manhattan distance then lowest saved index.
    3. Pass 2: assign remaining windows (including those with missing AX frames)
       in ascending `window_id` order to remaining unconsumed saved entries in
       saved array order.
    """
    ordered = sorted(new_windows, key=lambda w: w.window_id)
    consumed: set[int] = set()
    assigned: dict[int, MatchResult] = {}

    # Pass 1: 8 px frame matching
    for w in ordered:
        if w.frame is None:
            continue
        best: Optional[tuple[float, int]] = None
        for idx, entry in enumerate(saved_entries):
            if idx in consumed or entry.frame is None:
                continue
            if w.frame.within(entry.frame, tolerance):
                dist = w.frame.manhattan(entry.frame)
                cand = (dist, idx)
                if best is None or cand < best:
                    best = cand
        if best is not None:
            dist, idx = best
            consumed.add(idx)
            assigned[w.window_id] = MatchResult(
                window_id=w.window_id,
                saved_index=idx,
                entry=saved_entries[idx],
                pass_used=1,
                manhattan=dist,
            )

    # Pass 2: registration-order fallback
    remaining = iter(idx for idx in range(len(saved_entries)) if idx not in consumed)
    for w in ordered:
        if w.window_id in assigned:
            continue
        idx = next(remaining, None)
        if idx is not None:
            consumed.add(idx)
            entry = saved_entries[idx]
            dist = (
                w.frame.manhattan(entry.frame)
                if (w.frame is not None and entry.frame is not None)
                else None
            )
            assigned[w.window_id] = MatchResult(
                window_id=w.window_id,
                saved_index=idx,
                entry=entry,
                pass_used=2,
                manhattan=dist,
            )
        else:
            assigned[w.window_id] = MatchResult(
                window_id=w.window_id,
                saved_index=None,
                entry=None,
                pass_used=None,
                manhattan=None,
            )

    return [assigned[w.window_id] for w in ordered]


# ---------------------------------------------------------------------------
# Unit tests for V80 (--self-test)
# ---------------------------------------------------------------------------

class TestV80BatchMatcher(unittest.TestCase):
    def test_pass1_exact_and_8px_boundary(self):
        saved = [
            SavedEntry("1", False, Frame(100, 50, 600, 700)),
            SavedEntry("2", True, Frame(800, 100, 500, 400)),
        ]
        # Exactly 8.0 px off on every component still matches Pass 1.
        batch_ok = [
            BatchWindow(20, Frame(808, 92, 508, 392)),
            BatchWindow(10, Frame(92, 58, 592, 708)),
        ]
        res = match_batch(saved, batch_ok, tolerance=8.0)
        self.assertEqual([r.window_id for r in res], [10, 20])
        self.assertEqual([(r.saved_index, r.pass_used) for r in res], [(0, 1), (1, 1)])
        self.assertAlmostEqual(res[0].manhattan, 32.0)

        # 8.01 px off on any single component misses Pass 1 and falls to Pass 2.
        for bad_frame in (
            Frame(108.01, 50, 600, 700),
            Frame(100, 41.99, 600, 700),
            Frame(100, 50, 608.01, 700),
            Frame(100, 50, 600, 691.99),
        ):
            r = match_batch([saved[0]], [BatchWindow(5, bad_frame)], tolerance=8.0)[0]
            self.assertEqual(r.pass_used, 2)
            self.assertEqual(r.saved_index, 0)

    def test_ascending_window_id_order(self):
        saved = [
            SavedEntry("A", False, Frame(0, 30, 1440, 800)),
            SavedEntry("B", False, Frame(0, 30, 1440, 800)),
        ]
        batch = [
            BatchWindow(300, Frame(0, 30, 1440, 800)),
            BatchWindow(100, Frame(0, 30, 1440, 800)),
        ]
        res = match_batch(saved, batch)
        self.assertEqual([r.window_id for r in res], [100, 300])
        self.assertEqual([r.entry.workspace for r in res], ["A", "B"])

    def test_pass1_tie_break_manhattan_then_lowest_index(self):
        saved = [
            SavedEntry("W0", True, Frame(100, 100, 500, 400)),  # manhattan 6 from (103, 103, 500, 400)
            SavedEntry("W1", True, Frame(102, 102, 500, 400)),  # manhattan 2 (closest)
            SavedEntry("W2", True, Frame(104, 104, 500, 400)),  # manhattan 2 (higher index)
        ]
        res = match_batch(saved, [BatchWindow(1, Frame(103, 103, 500, 400))])
        self.assertEqual(res[0].saved_index, 1)
        self.assertEqual(res[0].entry.workspace, "W1")
        self.assertEqual(res[0].pass_used, 1)

    def test_pass1_one_to_one_consumption(self):
        saved = [
            SavedEntry("1", False, Frame(0, 30, 720, 794)),
            SavedEntry("2", False, Frame(0, 30, 720, 794)),
        ]
        batch = [
            BatchWindow(11, Frame(0, 30, 720, 794)),
            BatchWindow(12, Frame(0, 30, 720, 794)),
        ]
        res = match_batch(saved, batch)
        self.assertEqual([(r.saved_index, r.pass_used) for r in res], [(0, 1), (1, 1)])

    def test_pass2_order_and_surplus_windows(self):
        saved = [
            SavedEntry("1", False, Frame(0, 30, 720, 794)),
            SavedEntry("2", True, Frame(720, 30, 720, 794)),
        ]
        batch = [
            BatchWindow(10, Frame(200, 200, 400, 300)),  # miss -> Pass 2 -> saved[0]
            BatchWindow(20, Frame(722, 28, 720, 794)),   # hit  -> Pass 1 -> saved[1]
            BatchWindow(30, Frame(500, 500, 400, 300)),  # surplus -> unmatched
        ]
        res = match_batch(saved, batch)
        self.assertEqual([(r.window_id, r.saved_index, r.pass_used) for r in res], [
            (10, 0, 2),
            (20, 1, 1),
            (30, None, None),
        ])

    def test_missing_ax_frame_skips_pass1(self):
        saved = [
            SavedEntry("1", False, Frame(0, 30, 720, 794)),
            SavedEntry("2", True, Frame(720, 30, 720, 794)),
        ]
        # Window 10 has no AX frame so it must not steal saved[0] from Window 20's Pass 1 match.
        batch = [
            BatchWindow(10, None),
            BatchWindow(20, Frame(0, 30, 720, 794)),
        ]
        res = match_batch(saved, batch)
        self.assertEqual([(r.window_id, r.saved_index, r.pass_used) for r in res], [
            (10, 1, 2),
            (20, 0, 1),
        ])

    def test_reversed_relaunch_order_recovered_by_frames(self):
        saved = [
            SavedEntry("1", False, Frame(0, 30, 720, 794)),
            SavedEntry("2", False, Frame(720, 30, 720, 794)),
            SavedEntry("3", True, Frame(300, 140, 620, 480)),
        ]
        # Reopened in reverse order (lowest new window_id is saved[2], highest is saved[0]) with jitter <= 4px.
        batch = [
            BatchWindow(501, Frame(302, 138, 620, 480)),
            BatchWindow(502, Frame(720, 31, 718, 794)),
            BatchWindow(503, Frame(1, 30, 720, 792)),
        ]
        res = match_batch(saved, batch)
        self.assertEqual([r.entry.workspace for r in res], ["3", "2", "1"])
        self.assertEqual([r.entry.is_floating for r in res], [True, False, False])
        self.assertTrue(all(r.pass_used == 1 for r in res))

    def test_title_blind_schema(self):
        saved_fields = {f.name for f in dataclasses.fields(SavedEntry)}
        batch_fields = {f.name for f in dataclasses.fields(BatchWindow)}
        self.assertEqual(saved_fields, {"workspace", "is_floating", "frame"})
        self.assertEqual(batch_fields, {"window_id", "frame"})


# ---------------------------------------------------------------------------
# Embedded Swift AX probe (exact CGWindowID + AXFrame semantics as AeroSpace)
# ---------------------------------------------------------------------------

AX_PROBE_SWIFT = r'''
import AppKit
import ApplicationServices
import Foundation

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

struct ProbeFrame: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

struct ProbeWindow: Codable {
    let windowId: UInt32
    let pid: Int32
    let bundleId: String
    let title: String
    let subrole: String
    let frame: ProbeFrame?
}

func getAttr(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var value: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
    return err == .success ? value : nil
}

func getFrame(_ el: AXUIElement) -> ProbeFrame? {
    guard let posVal = getAttr(el, kAXPositionAttribute),
          let sizeVal = getAttr(el, kAXSizeAttribute) else {
        return nil
    }
    var pos = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pos),
          AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
        return nil
    }
    return ProbeFrame(x: Double(pos.x), y: Double(pos.y), width: Double(size.width), height: Double(size.height))
}

func setFrame(_ el: AXUIElement, x: Double, y: Double, w: Double, h: Double) -> Bool {
    var pos = CGPoint(x: x, y: y)
    var size = CGSize(width: w, height: h)
    guard let posVal = AXValueCreate(.cgPoint, &pos),
          let sizeVal = AXValueCreate(.cgSize, &size) else {
        return false
    }
    // Position -> Size -> Position handles macOS cross-display/clamped resize semantics.
    let e1 = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, posVal)
    let e2 = AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, sizeVal)
    _ = AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, posVal)
    return e1 == .success || e2 == .success
}

func listWindows(bundleFilter: Set<String>) -> [ProbeWindow] {
    var result: [ProbeWindow] = []
    for app in NSWorkspace.shared.runningApplications {
        guard let bid = app.bundleIdentifier else { continue }
        if !bundleFilter.isEmpty && !bundleFilter.contains(bid) { continue }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        guard let rawWindows = getAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else { continue }
        for winEl in rawWindows {
            var wid: CGWindowID = 0
            guard _AXUIElementGetWindow(winEl, &wid) == .success, wid != 0 else { continue }
            let subrole = (getAttr(winEl, kAXSubroleAttribute) as? String) ?? ""
            let role = (getAttr(winEl, kAXRoleAttribute) as? String) ?? ""
            if role != kAXWindowRole { continue }
            if !subrole.isEmpty && subrole != kAXStandardWindowSubrole { continue }
            let minimized = (getAttr(winEl, kAXMinimizedAttribute) as? Bool) ?? false
            if minimized { continue }
            let title = (getAttr(winEl, kAXTitleAttribute) as? String) ?? ""
            result.append(ProbeWindow(
                windowId: wid,
                pid: app.processIdentifier,
                bundleId: bid,
                title: title,
                subrole: subrole,
                frame: getFrame(winEl)
            ))
        }
    }
    result.sort { $0.windowId < $1.windowId }
    return result
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fputs("usage: ax-probe <screen|list [bundle...]|set-frame pid wid x y w h|running bundle|quit bundle|close-windows bundle|activate bundle>\n", stderr)
    exit(2)
}

if !AXIsProcessTrusted() {
    fputs("ERROR: AXIsProcessTrusted() is false\n", stderr)
    exit(3)
}

let encoder = JSONEncoder()
switch cmd {
case "screen":
    guard let screen = NSScreen.main ?? NSScreen.screens.first else {
        fputs("no screen\n", stderr)
        exit(1)
    }
    // Convert AppKit bottom-left visibleFrame to AX top-left coordinates.
    let f = screen.frame
    let v = screen.visibleFrame
    let axY = f.height - (v.origin.y + v.height)
    let out = ProbeFrame(x: Double(v.origin.x), y: Double(axY), width: Double(v.width), height: Double(v.height))
    let data = try! encoder.encode(out)
    print(String(data: data, encoding: .utf8)!)

case "list":
    let filter = Set(args.dropFirst())
    let wins = listWindows(bundleFilter: filter)
    let data = try! encoder.encode(wins)
    print(String(data: data, encoding: .utf8)!)

case "running":
    guard args.count == 2 else { exit(2) }
    let bid = args[1]
    let isRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bid && !$0.isTerminated }
    print(isRunning ? "true" : "false")

case "quit":
    guard args.count == 2 else { exit(2) }
    let bid = args[1]
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bid {
        _ = app.terminate()
    }
    print("ok")

case "activate":
    guard args.count == 2 else { exit(2) }
    let bid = args[1]
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bid {
        _ = app.activate(options: [])
    }
    print("ok")

case "close-windows":
    guard args.count == 2 else { exit(2) }
    let bid = args[1]
    for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bid {
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        guard let rawWindows = getAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else { continue }
        for winEl in rawWindows {
            if let btn = getAttr(winEl, kAXCloseButtonAttribute) {
                _ = AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
            }
        }
    }
    print("ok")

case "set-frame":
    guard args.count == 7,
          let pid = Int32(args[1]),
          let targetWid = UInt32(args[2]),
          let x = Double(args[3]),
          let y = Double(args[4]),
          let w = Double(args[5]),
          let h = Double(args[6]) else {
        fputs("usage: ax-probe set-frame pid wid x y w h\n", stderr)
        exit(2)
    }
    let appEl = AXUIElementCreateApplication(pid)
    guard let rawWindows = getAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
        fputs("no windows for pid \(pid)\n", stderr)
        exit(1)
    }
    var found = false
    for winEl in rawWindows {
        var wid: CGWindowID = 0
        if _AXUIElementGetWindow(winEl, &wid) == .success && wid == targetWid {
            _ = setFrame(winEl, x: x, y: y, w: w, h: h)
            found = true
            break
        }
    }
    if !found {
        fputs("window \(targetWid) not found for pid \(pid)\n", stderr)
        exit(1)
    }
    print("ok")

default:
    fputs("unknown cmd: \(cmd)\n", stderr)
    exit(2)
}
'''


# ---------------------------------------------------------------------------
# Host transport (local / SSH / Tart VM)
# ---------------------------------------------------------------------------

class Host:
    def __init__(self, ssh_target: Optional[str], ssh_opts: Sequence[str]):
        self.ssh = (["ssh", *ssh_opts, ssh_target] if ssh_target else None)
        self.label = ssh_target or "local"

    def sh(self, script: str, check: bool = True, input_text: Optional[str] = None) -> subprocess.CompletedProcess[str]:
        argv = [*self.ssh, script] if self.ssh else ["bash", "-lc", script]
        r = subprocess.run(argv, input=input_text, capture_output=True, text=True)
        if check and r.returncode != 0:
            raise RuntimeError(f"cmd failed (rc={r.returncode}): {script}\nstderr: {r.stderr.strip()}")
        return r

    def compile_probe(self, remote_bin: str = "/tmp/placement-recall-probe") -> str:
        remote_src = f"{remote_bin}.swift"
        self.sh(f"cat > {shlex.quote(remote_src)}", input_text=AX_PROBE_SWIFT)
        self.sh(f"swiftc -O {shlex.quote(remote_src)} -o {shlex.quote(remote_bin)}")
        return remote_bin


def resolve_tart_ssh(vm: str, user: str) -> tuple[str, list[str]]:
    r = subprocess.run(["tart", "ip", vm], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        raise RuntimeError(f"tart ip {vm} failed: {r.stderr.strip()}")
    ip = r.stdout.strip()
    opts = [
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=no",
        "-o", "UserKnownHostsFile=/dev/null",
        "-o", "LogLevel=ERROR",
        "-o", "ConnectTimeout=5",
    ]
    return f"{user}@{ip}", opts


# ---------------------------------------------------------------------------
# Live trial app definitions (multi-window + single-window daily apps)
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class WindowPlan:
    label: str
    workspace: str
    is_floating: bool
    frame: Frame


@dataclass(frozen=True)
class AppScenario:
    name: str
    bundle_id: str
    app_name: str
    kind: str  # "multi" | "single"
    plans: tuple[WindowPlan, ...]
    needs_keep_windows: bool = True
    quit_method: str = "osascript"  # "osascript" | "finder"


def make_scenarios(screen: Frame, variant: int = 0) -> list[AppScenario]:
    """Build labeled multi-window and single-window scenarios scaled to `screen`.

    `variant` rotates layout patterns across trials:
      - variant 0: distinct tiled halves + floating rects across 3 workspaces
      - variant 1: distinct tiled thirds/quadrants + shifted floating rects
      - variant 2: includes same-geometry full-screen tiles across workspaces
        for TextEdit (stress-testing Pass 1 ties + Pass 2 registration order)
    """
    sx, sy, sw, sh = screen.x, screen.y, screen.width, screen.height
    half_w = round(sw / 2)
    half_h = round(sh / 2)

    left_tile = Frame(sx, sy, half_w, sh)
    right_tile = Frame(sx + half_w, sy, sw - half_w, sh)
    top_tile = Frame(sx, sy, sw, half_h)
    bot_tile = Frame(sx, sy + half_h, sw, sh - half_h)
    full_tile = Frame(sx, sy, sw, sh)
    float_a = Frame(sx + 120 + variant * 30, sy + 70 + variant * 20, 560, 420)
    float_b = Frame(sx + 460 - variant * 25, sy + 140 + variant * 15, 600, 440)
    float_c = Frame(sx + 240 + variant * 20, sy + 110 + variant * 25, 520, 380)

    if variant % 3 == 0:
        te_plans = (
            WindowPlan("alpha.txt", "1", False, left_tile),
            WindowPlan("beta.txt", "2", False, right_tile),
            WindowPlan("gamma.txt", "3", True, float_a),
        )
    elif variant % 3 == 1:
        te_plans = (
            WindowPlan("alpha.txt", "2", False, top_tile),
            WindowPlan("beta.txt", "3", True, float_b),
            WindowPlan("gamma.txt", "1", False, bot_tile),
        )
    else:
        # Two full-screen tiled windows on different workspaces + one floating window.
        te_plans = (
            WindowPlan("alpha.txt", "1", False, full_tile),
            WindowPlan("beta.txt", "2", False, full_tile),
            WindowPlan("gamma.txt", "3", True, float_c),
        )

    safari_plans = (
        WindowPlan("PageAlpha", "1", False, left_tile if variant % 2 == 0 else top_tile),
        WindowPlan("Start Page", "2", True if variant % 3 == 2 else False, float_b if variant % 3 == 2 else (right_tile if variant % 2 == 0 else bot_tile)),
    )

    finder_plans = (
        WindowPlan("DirAlpha", "1", False, left_tile if variant % 2 == 0 else top_tile),
        WindowPlan("DirBeta", "2", False, right_tile if variant % 2 == 0 else bot_tile),
        WindowPlan("DirGamma", "3", True, float_b if variant % 2 == 0 else float_a),
    )

    preview_plans = (
        WindowPlan("img-alpha.png", "1", False, left_tile if variant % 2 == 0 else right_tile),
        WindowPlan("img-beta.png", "2", True, float_c if variant % 2 == 0 else float_a),
    )

    terminal_plans = (
        WindowPlan("term-alpha", "4", False, left_tile if variant % 2 == 0 else top_tile),
        WindowPlan("term-beta", "5", False, right_tile if variant % 2 == 0 else bot_tile),
    )

    calc_plans = (
        WindowPlan("Calculator", "6", True, Frame(sx + 180 + variant * 40, sy + 120 + variant * 20, 320, 460)),
    )

    dict_plans = (
        WindowPlan("Dictionary", "7", False, full_tile if variant % 2 == 0 else right_tile),
    )

    fontbook_plans = (
        WindowPlan("Font Book", "8", True, Frame(sx + 200 + variant * 35, sy + 90 + variant * 25, 860, 560)),
    )

    return [
        AppScenario("safari", "com.apple.Safari", "Safari", "multi", safari_plans, needs_keep_windows=False),
        AppScenario("textedit", "com.apple.TextEdit", "TextEdit", "multi", te_plans, needs_keep_windows=True),
        AppScenario("preview", "com.apple.Preview", "Preview", "multi", preview_plans, needs_keep_windows=True),
        AppScenario("terminal", "com.apple.Terminal", "Terminal", "multi", terminal_plans, needs_keep_windows=True),
        AppScenario("finder", "com.apple.finder", "Finder", "multi", finder_plans, needs_keep_windows=False, quit_method="finder"),
        AppScenario("calculator", "com.apple.calculator", "Calculator", "single", calc_plans, needs_keep_windows=False),
        AppScenario("dictionary", "com.apple.Dictionary", "Dictionary", "single", dict_plans, needs_keep_windows=False),
        AppScenario("fontbook", "com.apple.FontBook", "Font Book", "single", fontbook_plans, needs_keep_windows=False),
    ]


class TrialRunner:
    def __init__(self, host: Host, probe_bin: str, workdir: str = "/tmp/placement-recall-docs"):
        self.host = host
        self.probe_bin = probe_bin
        self.workdir = workdir

    def screen_frame(self) -> Frame:
        r = self.host.sh(f"{shlex.quote(self.probe_bin)} screen")
        return Frame.from_dict(json.loads(r.stdout))  # type: ignore[return-value]

    def list_windows(self, bundle_id: str) -> list[dict[str, Any]]:
        r = self.host.sh(f"{shlex.quote(self.probe_bin)} list {shlex.quote(bundle_id)}")
        return json.loads(r.stdout)

    def set_frame(self, pid: int, wid: int, frame: Frame) -> None:
        self.host.sh(
            f"{shlex.quote(self.probe_bin)} set-frame {pid} {wid} "
            f"{frame.x:.1f} {frame.y:.1f} {frame.width:.1f} {frame.height:.1f}",
            check=False,
        )

    def prepare_fixtures(self) -> None:
        # Create labeled text files, folders, minimal PNGs, HTML page, and Terminal .command scripts.
        setup_py = f"""
import os, stat, struct, zlib
root = {self.workdir!r}
os.makedirs(root, exist_ok=True)
for name in ("alpha.txt", "beta.txt", "gamma.txt"):
    with open(os.path.join(root, name), "w") as f:
        f.write("placement recall fixture: " + name + "\\n")
with open(os.path.join(root, "page-alpha.html"), "w") as f:
    f.write("<!doctype html><html><head><title>PageAlpha</title></head><body>Alpha</body></html>\\n")
for d in ("DirAlpha", "DirBeta", "DirGamma"):
    os.makedirs(os.path.join(root, d), exist_ok=True)
for t in ("term-alpha", "term-beta"):
    p = os.path.join(root, t + ".command")
    with open(p, "w") as f:
        f.write("#!/bin/zsh\\nprintf '\\\\033]0;" + t + "\\\\007'\\nexec /bin/zsh -i\\n")
    os.chmod(p, os.stat(p).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
def write_png(path, r, g, b):
    w, h = 640, 480
    raw = b"".join(b"\\x00" + bytes([r, g, b]) * w for _ in range(h))
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    png = b"\\x89PNG\\r\\n\\x1a\\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)
write_png(os.path.join(root, "img-alpha.png"), 40, 120, 200)
write_png(os.path.join(root, "img-beta.png"), 200, 90, 50)
"""
        self.host.sh("python3 -", input_text=setup_py)

    def read_default(self, domain: str, key: str) -> Optional[str]:
        r = self.host.sh(f"defaults read {shlex.quote(domain)} {shlex.quote(key)} 2>/dev/null || true", check=False)
        val = r.stdout.strip()
        return val if val else None

    def write_bool_default(self, domain: str, key: str, value: bool) -> None:
        self.host.sh(
            f"defaults write {shlex.quote(domain)} {shlex.quote(key)} -bool {'true' if value else 'false'}",
            check=False,
        )

    def restore_bool_default(self, domain: str, key: str, prev: Optional[str]) -> None:
        if prev is None:
            self.host.sh(f"defaults delete {shlex.quote(domain)} {shlex.quote(key)} 2>/dev/null || true", check=False)
        else:
            self.write_bool_default(domain, key, prev in ("1", "true", "YES"))

    def wait_for_windows(self, bundle_id: str, min_count: int, timeout: float = 12.0) -> list[dict[str, Any]]:
        deadline = time.monotonic() + timeout
        last: list[dict[str, Any]] = []
        while time.monotonic() < deadline:
            last = self.list_windows(bundle_id)
            if len(last) >= min_count:
                return last
            time.sleep(0.25)
        return last

    def is_running(self, bundle_id: str) -> bool:
        r = self.host.sh(f"{shlex.quote(self.probe_bin)} running {shlex.quote(bundle_id)}", check=False)
        return r.stdout.strip() == "true"

    def wait_for_exit(self, bundle_id: str, timeout: float = 8.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if not self.is_running(bundle_id):
                return True
            time.sleep(0.2)
        return False

    def close_all_windows(self, bundle_id: str) -> None:
        for _ in range(3):
            if not self.list_windows(bundle_id):
                return
            self.host.sh(f"{shlex.quote(self.probe_bin)} close-windows {shlex.quote(bundle_id)}", check=False)
            time.sleep(0.35)

    def quit_app(self, sc: AppScenario) -> None:
        if not self.is_running(sc.bundle_id):
            return
        if sc.quit_method == "finder":
            # Send SIGTERM to Finder so launchd cleanly restarts it with persisted windows.
            old_pids = {w["pid"] for w in self.list_windows(sc.bundle_id)}
            self.host.sh("killall -TERM Finder 2>/dev/null || true", check=False)
            deadline = time.monotonic() + 8.0
            while time.monotonic() < deadline:
                cur_pids = {w["pid"] for w in self.list_windows(sc.bundle_id)}
                if cur_pids and cur_pids.isdisjoint(old_pids):
                    return
                time.sleep(0.25)
            return
        self.host.sh(f"{shlex.quote(self.probe_bin)} quit {shlex.quote(sc.bundle_id)}", check=False)
        if not self.wait_for_exit(sc.bundle_id, timeout=8.0):
            self.host.sh(f"pkill -x {shlex.quote(sc.app_name)} || true", check=False)
            self.wait_for_exit(sc.bundle_id, timeout=4.0)

    def reset_app_windows(self, sc: AppScenario) -> None:
        """Close any pre-existing windows so each trial starts from a clean slate."""
        if not self.is_running(sc.bundle_id):
            return
        if sc.name == "finder":
            self.close_all_windows(sc.bundle_id)
            return
        self.close_all_windows(sc.bundle_id)
        self.quit_app(sc)

    def open_initial_windows(self, sc: AppScenario) -> None:
        if sc.name == "safari":
            self.host.sh(f"open -a Safari {shlex.quote(self.workdir + '/page-alpha.html')}")
            self.wait_for_windows(sc.bundle_id, 1, timeout=10.0)
            time.sleep(0.8)
            self.host.sh(f"{shlex.quote(self.probe_bin)} activate {shlex.quote(sc.bundle_id)}", check=False)
            time.sleep(0.4)
            # Open second Safari window via Cmd+N (keyCode 45 = 'n').
            self.host.sh(
                'swift -e "import CoreGraphics; let s = CGEventSource(stateID: .hidSystemState); '
                'let d = CGEvent(keyboardEventSource: s, virtualKey: 45, keyDown: true)!; d.flags = .maskCommand; d.post(tap: .cghidEventTap); '
                'let u = CGEvent(keyboardEventSource: s, virtualKey: 45, keyDown: false)!; u.flags = .maskCommand; u.post(tap: .cghidEventTap)"'
            )
            time.sleep(1.0)
        elif sc.name == "textedit":
            for p in sc.plans:
                path = f"{self.workdir}/{p.label}"
                self.host.sh(f"open -a TextEdit {shlex.quote(path)}")
                time.sleep(0.4)
        elif sc.name == "preview":
            for p in sc.plans:
                path = f"{self.workdir}/{p.label}"
                self.host.sh(f"open -a Preview {shlex.quote(path)}")
                time.sleep(0.4)
        elif sc.name == "finder":
            for p in sc.plans:
                path = f"{self.workdir}/{p.label}"
                self.host.sh(f"open -a Finder {shlex.quote(path)}")
                time.sleep(0.4)
        elif sc.name == "terminal":
            for p in sc.plans:
                path = f"{self.workdir}/{p.label}.command"
                self.host.sh(f"open -a Terminal {shlex.quote(path)}")
                time.sleep(0.6)
        else:
            self.host.sh(f"open -a {shlex.quote(sc.app_name)}")

    def relaunch_app(self, sc: AppScenario) -> None:
        if sc.quit_method == "finder":
            # Finder is auto-relaunched by launchd after SIGTERM; ensure it is active.
            self.host.sh("open -a Finder")
            return
        self.host.sh(f"open -a {shlex.quote(sc.app_name)}")

    def match_ground_truth_label(self, sc: AppScenario, title: str) -> Optional[str]:
        """Map live AX window title to one of the scenario's ground-truth labels (oracle only)."""
        if sc.kind == "single":
            return sc.plans[0].label
        low = title.lower()
        for p in sc.plans:
            stem = os.path.splitext(p.label)[0].lower()
            if p.label.lower() in low or stem in low:
                return p.label
        return None

    def run_scenario(self, sc: AppScenario, trial: int, tolerance: float = 8.0) -> dict[str, Any]:
        prev_global_keep = self.read_default("-g", "NSQuitAlwaysKeepsWindows") if sc.needs_keep_windows else None
        prev_app_keep = self.read_default(sc.bundle_id, "NSQuitAlwaysKeepsWindows") if sc.needs_keep_windows else None
        prev_safari_restore = self.read_default("com.apple.Safari", "AlwaysRestoreSessionAtLaunch") if sc.name == "safari" else None
        if sc.needs_keep_windows:
            self.write_bool_default("-g", "NSQuitAlwaysKeepsWindows", True)
            self.write_bool_default(sc.bundle_id, "NSQuitAlwaysKeepsWindows", True)
        if sc.name == "safari":
            self.write_bool_default("com.apple.Safari", "AlwaysRestoreSessionAtLaunch", True)

        try:
            self.reset_app_windows(sc)
            self.open_initial_windows(sc)
            live = self.wait_for_windows(sc.bundle_id, len(sc.plans), timeout=12.0)
            time.sleep(0.8)
            live = self.list_windows(sc.bundle_id)

            # Map initial windows to plans via ground-truth label and place at planned frames.
            plan_by_label = {p.label: p for p in sc.plans}
            placed_ids: dict[str, int] = {}
            for w in live:
                lbl = self.match_ground_truth_label(sc, w["title"])
                if lbl is None or lbl in placed_ids:
                    continue
                p = plan_by_label[lbl]
                self.set_frame(w["pid"], w["windowId"], p.frame)
                placed_ids[lbl] = w["windowId"]

            # Allow macOS app state / window frame persistence to settle (simulating V78 settled state).
            time.sleep(2.0)
            settled = self.list_windows(sc.bundle_id)

            # Build title-free SavedEntry list in ascending window_id order + separate oracle ground truth.
            saved_entries: list[SavedEntry] = []
            saved_debug: list[dict[str, Any]] = []
            oracle_gt: dict[str, dict[str, Any]] = {}
            for w in sorted(settled, key=lambda item: item["windowId"]):
                lbl = self.match_ground_truth_label(sc, w["title"])
                if lbl is None or lbl in oracle_gt:
                    continue
                p = plan_by_label[lbl]
                fr = Frame.from_dict(w["frame"])
                saved_entries.append(SavedEntry(workspace=p.workspace, is_floating=p.is_floating, frame=fr))
                saved_debug.append({
                    "label": lbl,
                    "window_id": w["windowId"],
                    "workspace": p.workspace,
                    "is_floating": p.is_floating,
                    "frame": fr.to_dict() if fr else None,
                })
                oracle_gt[lbl] = {
                    "workspace": p.workspace,
                    "is_floating": p.is_floating,
                    "saved_frame": fr.to_dict() if fr else None,
                    "saved_index": len(saved_entries) - 1,
                }

            if len(saved_entries) != len(sc.plans):
                return {
                    "trial": trial,
                    "app": sc.name,
                    "bundle_id": sc.bundle_id,
                    "kind": sc.kind,
                    "status": "setup_incomplete",
                    "expected": len(sc.plans),
                    "captured": len(saved_entries),
                    "correct": 0,
                    "total": len(sc.plans),
                    "saved": saved_debug,
                    "relaunch": [],
                    "note": f"only captured {len(saved_entries)}/{len(sc.plans)} labeled windows",
                }

            # Quit cleanly and relaunch while NO WM lays out the new windows -> exact pre-layout AX frames.
            self.quit_app(sc)
            time.sleep(1.0)
            self.relaunch_app(sc)
            relaunched = self.wait_for_windows(sc.bundle_id, len(saved_entries), timeout=14.0)
            time.sleep(1.2)
            relaunched = self.list_windows(sc.bundle_id)

            # Build title-free BatchWindow list for V80 matcher; keep titles strictly in oracle lookup.
            batch: list[BatchWindow] = []
            oracle_by_wid: dict[int, dict[str, Any]] = {}
            for w in sorted(relaunched, key=lambda item: item["windowId"]):
                lbl = self.match_ground_truth_label(sc, w["title"])
                if lbl is None or lbl not in oracle_gt:
                    continue
                if any(v["label"] == lbl for v in oracle_by_wid.values()):
                    continue
                fr = Frame.from_dict(w["frame"])
                batch.append(BatchWindow(window_id=w["windowId"], frame=fr))
                oracle_by_wid[w["windowId"]] = {
                    "label": lbl,
                    "title": w["title"],
                    "frame": fr.to_dict() if fr else None,
                }

            results = match_batch(saved_entries, batch, tolerance=tolerance)

            window_records: list[dict[str, Any]] = []
            correct = 0
            pass1_hits = 0
            pass2_hits = 0
            pass1_correct = 0
            pass2_correct = 0
            reopened_labels: set[str] = set()

            for res in results:
                meta = oracle_by_wid[res.window_id]
                lbl = meta["label"]
                reopened_labels.add(lbl)
                gt = oracle_gt[lbl]
                gt_frame = Frame.from_dict(gt["saved_frame"])
                got_frame = Frame.from_dict(meta["frame"])
                true_drift = (
                    got_frame.deltas(gt_frame)
                    if (got_frame is not None and gt_frame is not None)
                    else None
                )
                is_correct = (
                    res.entry is not None
                    and res.entry.workspace == gt["workspace"]
                    and res.entry.is_floating == gt["is_floating"]
                )
                if is_correct:
                    correct += 1
                if res.pass_used == 1:
                    pass1_hits += 1
                    if is_correct:
                        pass1_correct += 1
                elif res.pass_used == 2:
                    pass2_hits += 1
                    if is_correct:
                        pass2_correct += 1

                window_records.append({
                    "label": lbl,
                    "window_id": res.window_id,
                    "gt_workspace": gt["workspace"],
                    "gt_is_floating": gt["is_floating"],
                    "gt_saved_index": gt["saved_index"],
                    "pred_workspace": res.entry.workspace if res.entry else None,
                    "pred_is_floating": res.entry.is_floating if res.entry else None,
                    "pred_saved_index": res.saved_index,
                    "pass_used": res.pass_used,
                    "matched_manhattan": res.manhattan,
                    "true_frame_drift_px": list(true_drift) if true_drift is not None else None,
                    "relaunch_frame": meta["frame"],
                    "correct": is_correct,
                })

            missing_on_relaunch = sorted(set(oracle_gt.keys()) - reopened_labels)
            # Denominator is total labeled windows in ground truth (or reopened? Count total ground-truth
            # windows so apps that fail to reopen a window are honestly penalized unless skipped).
            total = len(saved_entries)
            reopened_total = len(batch)
            return {
                "trial": trial,
                "app": sc.name,
                "bundle_id": sc.bundle_id,
                "kind": sc.kind,
                "status": "ok" if not missing_on_relaunch else "partial_reopen",
                "correct": correct,
                "total": total,
                "reopened_total": reopened_total,
                "pass1_hits": pass1_hits,
                "pass1_correct": pass1_correct,
                "pass2_hits": pass2_hits,
                "pass2_correct": pass2_correct,
                "saved_order": [d["label"] for d in saved_debug],
                "relaunch_order": [w["label"] for w in window_records],
                "missing_on_relaunch": missing_on_relaunch,
                "saved": saved_debug,
                "windows": window_records,
            }
        finally:
            self.reset_app_windows(sc)
            if sc.needs_keep_windows:
                self.restore_bool_default(sc.bundle_id, "NSQuitAlwaysKeepsWindows", prev_app_keep)
                self.restore_bool_default("-g", "NSQuitAlwaysKeepsWindows", prev_global_keep)
            if sc.name == "safari":
                self.restore_bool_default("com.apple.Safari", "AlwaysRestoreSessionAtLaunch", prev_safari_restore)


# ---------------------------------------------------------------------------
# Summary & CLI
# ---------------------------------------------------------------------------

def summarize(records: Sequence[dict[str, Any]], pass_bar: float = 0.80) -> dict[str, Any]:
    total_correct = sum(r["correct"] for r in records)
    total_windows = sum(r["total"] for r in records)
    total_reopened = sum(r.get("reopened_total", r["total"]) for r in records)
    p1_hits = sum(r.get("pass1_hits", 0) for r in records)
    p1_ok = sum(r.get("pass1_correct", 0) for r in records)
    p2_hits = sum(r.get("pass2_hits", 0) for r in records)
    p2_ok = sum(r.get("pass2_correct", 0) for r in records)

    by_kind: dict[str, dict[str, int]] = {}
    by_app: dict[str, dict[str, int]] = {}
    for r in records:
        k = r["kind"]
        by_kind.setdefault(k, {"correct": 0, "total": 0, "reopened": 0})
        by_kind[k]["correct"] += r["correct"]
        by_kind[k]["total"] += r["total"]
        by_kind[k]["reopened"] += r.get("reopened_total", r["total"])

        a = r["app"]
        by_app.setdefault(a, {"correct": 0, "total": 0, "reopened": 0, "p1_hits": 0, "p1_ok": 0, "p2_hits": 0, "p2_ok": 0})
        by_app[a]["correct"] += r["correct"]
        by_app[a]["total"] += r["total"]
        by_app[a]["reopened"] += r.get("reopened_total", r["total"])
        by_app[a]["p1_hits"] += r.get("pass1_hits", 0)
        by_app[a]["p1_ok"] += r.get("pass1_correct", 0)
        by_app[a]["p2_hits"] += r.get("pass2_hits", 0)
        by_app[a]["p2_ok"] += r.get("pass2_correct", 0)

    drifts = []
    for r in records:
        for w in r.get("windows", []):
            if w.get("true_frame_drift_px") is not None:
                drifts.append(max(w["true_frame_drift_px"]))

    overall_rate = (total_correct / total_windows) if total_windows else 0.0
    reopened_rate = (total_correct / total_reopened) if total_reopened else 0.0
    return {
        "overall": {"correct": total_correct, "total": total_windows, "rate": overall_rate},
        "reopened_only": {"correct": total_correct, "total": total_reopened, "rate": reopened_rate},
        "pass1": {"hits": p1_hits, "correct": p1_ok},
        "pass2": {"hits": p2_hits, "correct": p2_ok},
        "by_kind": by_kind,
        "by_app": by_app,
        "max_component_drift_px": {
            "count": len(drifts),
            "median": statistics.median(drifts) if drifts else None,
            "max": max(drifts) if drifts else None,
        },
        "pass_bar": pass_bar,
        "passed": overall_rate >= pass_bar and total_windows > 0,
    }


def main() -> None:
    ap = argparse.ArgumentParser(description="SPEC T65 Layer 2 placement-recall prototype (V80)")
    ap.add_argument("--self-test", action="store_true", help="run pure V80 unit tests and exit")
    ap.add_argument("--vm", help="Tart VM name (e.g. aero-probe or mac_jr)")
    ap.add_argument("--vm-user", default="admin", help="SSH user for Tart VM (default: admin)")
    ap.add_argument("--ssh", help="SSH target user@host (alternative to --vm)")
    ap.add_argument("--ssh-opt", action="append", default=[], help="extra ssh option(s)")
    ap.add_argument("--local", action="store_true", help="run against local desktop scratch apps")
    ap.add_argument("--apps", default="safari,textedit,preview,terminal,calculator,dictionary,fontbook",
                    help="comma-separated scenario names to run")
    ap.add_argument("--trials", type=int, default=3, help="number of layout/relaunch trials per app (default: 3)")
    ap.add_argument("--tolerance", type=float, default=8.0, help="Pass 1 per-component tolerance in px (default: 8.0)")
    ap.add_argument("--pass-bar", type=float, default=0.80, help="blocking recall bar (default: 0.80)")
    ap.add_argument("--log", help="optional path to append JSONL trial logs")
    args = ap.parse_args()

    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(TestV80BatchMatcher)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        sys.exit(0 if result.wasSuccessful() else 1)

    if args.vm:
        target, opts = resolve_tart_ssh(args.vm, args.vm_user)
        host = Host(target, [*opts, *args.ssh_opt])
    elif args.ssh:
        host = Host(args.ssh, args.ssh_opt)
    elif args.local:
        host = Host(None, [])
    else:
        ap.error("choose one of --self-test, --vm <name>, --ssh <user@host>, or --local")

    probe_bin = host.compile_probe()
    runner = TrialRunner(host, probe_bin)
    runner.prepare_fixtures()
    screen = runner.screen_frame()
    wanted_apps = {a.strip().lower() for a in args.apps.split(",") if a.strip()}

    print(f"Host: {host.label} | Screen AX visibleFrame: {screen.to_dict()} | Trials: {args.trials} | Tol: {args.tolerance}px", flush=True)

    records: list[dict[str, Any]] = []
    log_fh = None
    if args.log:
        os.makedirs(os.path.dirname(os.path.abspath(args.log)), exist_ok=True)
        log_fh = open(args.log, "a")
        log_fh.write(json.dumps({
            "meta": {
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "host": host.label,
                "screen": screen.to_dict(),
                "trials": args.trials,
                "tolerance_px": args.tolerance,
                "apps": sorted(wanted_apps),
            }
        }) + "\n")
        log_fh.flush()

    try:
        for trial in range(args.trials):
            scenarios = [sc for sc in make_scenarios(screen, variant=trial) if sc.name in wanted_apps]
            for sc in scenarios:
                rec = runner.run_scenario(sc, trial=trial, tolerance=args.tolerance)
                records.append(rec)
                if log_fh:
                    log_fh.write(json.dumps(rec) + "\n")
                    log_fh.flush()
                rate_pct = (100.0 * rec["correct"] / rec["total"]) if rec["total"] else 0.0
                print(
                    f"trial {trial} | {sc.name:10} ({sc.kind:6}) | "
                    f"{rec['correct']}/{rec['total']} ({rate_pct:5.1f}%) | "
                    f"P1={rec.get('pass1_correct', 0)}/{rec.get('pass1_hits', 0)} "
                    f"P2={rec.get('pass2_correct', 0)}/{rec.get('pass2_hits', 0)} | "
                    f"status={rec['status']}",
                    flush=True,
                )
    finally:
        if log_fh:
            log_fh.close()

    summary = summarize(records, pass_bar=args.pass_bar)
    ov = summary["overall"]
    ro = summary["reopened_only"]
    print("\n=== SUMMARY ===")
    print(f"Overall recall:        {ov['correct']}/{ov['total']} ({ov['rate']*100:.1f}%) [bar >= {args.pass_bar*100:.0f}%]")
    print(f"Reopened-only recall:  {ro['correct']}/{ro['total']} ({ro['rate']*100:.1f}%)")
    print(
        f"Pass breakdown:        Pass 1 (<= {args.tolerance:g}px) = {summary['pass1']['correct']}/{summary['pass1']['hits']} | "
        f"Pass 2 (order) = {summary['pass2']['correct']}/{summary['pass2']['hits']}"
    )
    for k, d in sorted(summary["by_kind"].items()):
        pct = 100.0 * d["correct"] / d["total"] if d["total"] else 0.0
        print(f"  {k:6}-window:       {d['correct']}/{d['total']} ({pct:.1f}%)")
    for a, d in sorted(summary["by_app"].items()):
        pct = 100.0 * d["correct"] / d["total"] if d["total"] else 0.0
        print(
            f"  {a:12}:        {d['correct']}/{d['total']} ({pct:.1f}%) "
            f"[reopened {d['reopened']}/{d['total']}, P1 {d['p1_ok']}/{d['p1_hits']}, P2 {d['p2_ok']}/{d['p2_hits']}]"
        )
    print(f"Verdict:               {'PASS' if summary['passed'] else 'FAIL'}")

    if args.log:
        with open(args.log, "a") as fh:
            fh.write(json.dumps({"summary": summary}) + "\n")

    sys.exit(0 if summary["passed"] else 1)


if __name__ == "__main__":
    main()
