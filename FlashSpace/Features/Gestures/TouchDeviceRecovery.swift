//
//  TouchDeviceRecovery.swift
//
//  Based on https://github.com/MediosZ/SwipeAeroSpace/pull/48 (MIT License)
//

import AppKit
import IOKit

/// On some wake ups macOS reports a trackpad as added before it reports it as removed.
/// AppKit then forgets the trackpad and `NSEvent.allTouches()` stays empty until the app
/// is restarted, although gesture events keep coming.
enum TouchDeviceRecovery {
    static let addedSelector = NSSelectorFromString("_touchDeviceAdded:")

    static var touchDeviceClass: NSObject.Type? {
        NSClassFromString("NSTouchDevice") as? NSObject.Type
    }

    /// Adds connected trackpads that AppKit has forgotten, only in this process.
    /// - Returns: ids of the restored trackpads
    @discardableResult
    static func restoreForgottenDevices() -> Set<UInt64> {
        guard let touchDeviceClass, touchDeviceClass.responds(to: addedSelector),
              let known = knownDevices() else { return [] }

        let forgotten = connectedDevices().subtracting(known)
        for id in forgotten {
            touchDeviceClass.perform(addedSelector, with: notification(for: id))
        }

        return forgotten.intersection(knownDevices() ?? [])
    }

    static func notification(for id: UInt64) -> Notification {
        Notification(
            name: Notification.Name("com.apple.MultitouchSupport.HID.DeviceAdded"),
            userInfo: ["Device ID": NSNumber(value: id)]
        )
    }

    /// - Returns: nil if this private API is no longer available
    static func knownDevices() -> Set<UInt64>? {
        let selector = NSSelectorFromString("touchDevices")
        guard let touchDeviceClass, touchDeviceClass.responds(to: selector),
              let devices = touchDeviceClass.perform(selector)?.takeUnretainedValue() as? [NSObject],
              devices.allSatisfy({ $0.responds(to: NSSelectorFromString("deviceID")) })
        else { return nil }

        return Set(devices.compactMap { ($0.value(forKey: "deviceID") as? NSNumber)?.uint64Value })
    }

    static func connectedDevices() -> Set<UInt64> {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleMultitouchDevice"),
            &iterator
        ) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var ids = Set<UInt64>()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            let id = IORegistryEntryCreateCFProperty(service, "Multitouch ID" as CFString, kCFAllocatorDefault, 0)
            if let id = id?.takeRetainedValue() as? NSNumber { ids.insert(id.uint64Value) }
        }
        return ids
    }
}
