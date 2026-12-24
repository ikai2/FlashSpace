// Needs FlashSpace running with an action for a horizontal swipe: swift Tests/SystemSwipe/main.swift
import AppKit
// Posts fake system swipes (began + cancelled, without the payload the Dock needs, so nothing moves)
// and checks which ones get past FlashSpace to the session level.
func f(_ n: UInt32) -> CGEventField { unsafeBitCast(n, to: CGEventField.self) }
let tag: Int64 = 424242
var seen: [Int64: Int] = [:]
let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: 1 << 30, callback: { _, _, ev, _ in
    if ev.getIntegerValueField(.eventSourceUserData) == 424242 { seen[ev.getIntegerValueField(f(123)), default: 0] += 1 }
    return Unmanaged.passUnretained(ev)
}, userInfo: nil)!
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
func post(motion: Int64, phase: Int64) {
    let e = CGEvent(source: nil)!
    e.setIntegerValueField(f(55), value: 30); e.setIntegerValueField(f(110), value: 23)
    e.setIntegerValueField(f(123), value: motion); e.setIntegerValueField(f(132), value: phase)
    e.setIntegerValueField(.eventSourceUserData, value: tag)
    e.post(tap: .cghidEventTap)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
    for motion in [Int64(1), 2] { for phase in [Int64(1), 8] { post(motion: motion, phase: phase) } }
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
    print("horizontal past FlashSpace: \(seen[1] ?? 0) of 2, vertical past FlashSpace: \(seen[2] ?? 0) of 2"); exit(0)
}
RunLoop.main.run()
