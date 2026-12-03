"""Compile and test the actual Swift gesture ledger without changing hotkeys."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "modules/window_switcher/native_guard.swift").read_text()
ledger = source.split("// BEGIN GESTURE LEDGER\n", 1)[1].split("// END GESTURE LEDGER", 1)[0]
checks = """
let gestures = CommandGestures()
_ = gestures.flags(commandDown: true, at: 100)
// Carbon A and B wait behind the modifier fence; do not publish provisional IDs.
let pendingPresses = [100.1, 100.3]
_ = gestures.flags(commandDown: false, at: 100.2)
_ = gestures.flags(commandDown: true, at: 100.25)
let first = gestures.press(at: pendingPresses[0])!
let second = gestures.press(at: pendingPresses[1])!
assert(first.id != second.id && first.ended == 100.2)
assert(second.started == 100.25 && second.ended == nil)
// All late steps before the release still belong to the same immutable interval.
assert(gestures.press(at: 100.15)!.id == first.id)
assert(gestures.press(at: 99) == nil)
_ = gestures.flags(commandDown: false, at: 100.24) // cannot create a negative interval
assert(gestures.gesture(second.id)!.ended == nil)
_ = gestures.flags(commandDown: false, at: 100.4)
assert(gestures.gesture(second.id)!.ended == 100.4)
// Another active key tap may delay Carbon until after both physical gestures.
assert(gestures.observeTab(id: 1, at: 100.1))
assert(gestures.observeTab(id: 1, at: 100.3))
assert(gestures.hotkey(id: 1, at: 101)!.id == first.id)
assert(gestures.hotkey(id: 1, at: 101.1)!.id == second.id)
// Secure Input without observable Tab falls back to the native timestamp.
assert(gestures.hotkey(id: 1, at: 100.15)!.id == first.id)
assert(gestures.hotkey(id: 1, at: 101) == nil)
// A late Shift modifier after a recovered release cannot split one gesture.
let recovered = CommandGestures()
_ = recovered.flags(commandDown: true, at: 300)
_ = recovered.flags(commandDown: false, at: 300.3)
_ = recovered.flags(commandDown: true, at: 300.1)
_ = recovered.flags(commandDown: false, at: 300.2)
assert(recovered.history.count == 1)
assert(recovered.press(at: 300.05)!.id == recovered.press(at: 300.15)!.id)
_ = recovered.flags(commandDown: true, at: 300.4)
assert(recovered.press(at: 300.45)!.id != recovered.press(at: 300.15)!.id)
let startup = CommandGestures()
_ = startup.flags(commandDown: true, at: 0)
assert(startup.press(at: 200)!.started == 0)
for index in 1...100 {
    _ = startup.flags(commandDown: false, at: Double(index * 10))
    _ = startup.flags(commandDown: true, at: Double(index * 10 + 1))
}
assert(startup.history.count == 64)

// Recovery when flagsChanged was missed (e.g. Secure Input, remote desktop, disabled tap).
let secureHold = CommandGestures()
_ = secureHold.flags(commandDown: true, at: 500.0)
_ = secureHold.flags(commandDown: false, at: 500.4)
// 113 seconds later, Carbon hotkey fires without any flagsChanged while Cmd is still held.
let recOpen = secureHold.recoverHotkey(at: 613.7, commandDown: true, activeTriggeredID: 1)!
assert(recOpen.id == 2 && recOpen.started == 613.7 && recOpen.ended == nil)
// A second Tab during the same hold reuses the recovered gesture.
assert(secureHold.press(at: 613.9)!.id == recOpen.id)
let recClosed = secureHold.flags(commandDown: false, at: 614.2)!
assert(recClosed.id == recOpen.id && recClosed.ended == 614.2)

// Synthetic / quick one-shot Cmd+Tab when Cmd is already up synthesizes a closed gesture.
let quick = secureHold.recoverHotkey(at: 700.0, commandDown: false, activeTriggeredID: recOpen.id)!
assert(quick.id == 3 && quick.started == 700.0 && quick.ended == 700.0)
// Tiny post-release jitter (<= 20ms) for the active gesture attaches instead of splitting.
let jitterEnd = secureHold.recoverHotkey(at: 700.015, commandDown: false, activeTriggeredID: quick.id)!
assert(jitterEnd.id == quick.id && jitterEnd.ended == 700.015)

// Small start-time jitter (e.g. flagsChanged timestamp == 0 fallback) adopts the open gesture.
let jitterStart = CommandGestures()
_ = jitterStart.flags(commandDown: true, at: 800.05)
let adopted = jitterStart.recoverHotkey(at: 800.0, commandDown: true)!
assert(adopted.id == 1 && adopted.started == 800.0 && adopted.ended == nil)

// Delayed missed hotkey arriving after a newer un-triggered open gesture keeps IDs monotonic.
let reordered = CommandGestures()
_ = reordered.flags(commandDown: true, at: 900.5) // id = 1, un-triggered
let past = reordered.recoverHotkey(at: 900.0, commandDown: true, activeTriggeredID: nil)!
assert(past.id == 1 && past.ended == 900.0)
let openAfter = reordered.press(at: 900.6)!
assert(openAfter.id == 2 && openAfter.ended == nil)
// If the newer open gesture is ALREADY active in Lua, drop an older pre-gesture hotkey safely.
assert(reordered.recoverHotkey(at: 900.1, commandDown: true, activeTriggeredID: openAfter.id) == nil)

// Tab observation buffer evicts oldest instead of overflowing.
let tabBuf = CommandGestures()
for i in 1...300 {
    assert(tabBuf.observeTab(id: 1, at: Double(i)))
}
assert(tabBuf.tabs.count == CommandGestures.maxTabs)
assert(tabBuf.tabs.first!.time == Double(300 - CommandGestures.maxTabs + 1))

print("PASS: immutable gesture intervals, delayed Carbon lookup, late steps, recovery and bounded history")
"""
with tempfile.TemporaryDirectory(prefix="window-switcher-gestures-") as directory:
    script = Path(directory) / "main.swift"
    binary = Path(directory) / "test"
    script.write_text(ledger + checks)
    subprocess.run(["/usr/bin/swiftc", "-module-cache-path", str(Path(directory) / "cache"),
                    str(script), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
