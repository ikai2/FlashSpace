// Needs a trackpad. Everything happens inside this process, other apps are not affected.
// Run from the repository root:
// swiftc FlashSpace/Features/Gestures/TouchDeviceRecovery.swift Tests/TouchDeviceRecovery/main.swift -o /tmp/touch-test && /tmp/touch-test

import AppKit

_ = NSApplication.shared

func expect(_ condition: Bool, _ message: String) {
    print(condition ? "ok  " : "FAIL", message)
    if !condition { exit(1) }
}

let connected = TouchDeviceRecovery.connectedDevices()
let known = TouchDeviceRecovery.knownDevices()
expect(known != nil, "private API is available")
guard let id = connected.intersection(known ?? []).first else {
    print("SKIP no trackpad, connected: \(connected), known: \(known ?? [])")
    exit(0)
}
expect(TouchDeviceRecovery.restoreForgottenDevices().isEmpty, "nothing to restore when healthy")

// Replay the wake up race: "added" is ignored for a known trackpad, then "removed" drops it
let touchDevice = TouchDeviceRecovery.touchDeviceClass!
touchDevice.perform(TouchDeviceRecovery.addedSelector, with: TouchDeviceRecovery.notification(for: id))
touchDevice.perform(NSSelectorFromString("_touchDeviceRemoved:"), with: TouchDeviceRecovery.notification(for: id))
expect(TouchDeviceRecovery.knownDevices()?.contains(id) == false, "the race makes AppKit forget the trackpad")

let start = Date()
expect(TouchDeviceRecovery.restoreForgottenDevices().contains(id), "the trackpad is restored")
expect(TouchDeviceRecovery.knownDevices()?.contains(id) == true, "AppKit knows the trackpad again")
print(String(format: "took %.2f ms", Date().timeIntervalSince(start) * 1000))
