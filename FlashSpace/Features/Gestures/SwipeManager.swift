//
//  SwipeManager.swift
//
//  Created by Wojciech Kulik on 22/03/2025.
//  Copyright © 2025 Wojciech Kulik. All rights reserved.
//
//  Based on: https://github.com/MediosZ/SwipeAeroSpace

import AppKit
import Combine
import os

/// The swipe that switches between Spaces, undocumented. The same values are used by
/// other open source apps, e.g. noswoosh.
private enum SystemSwipe {
    static let eventType: UInt32 = 30

    static func isHorizontal(_ event: CGEvent) -> Bool {
        value(110, of: event) == 23 && value(123, of: event) == 1
    }

    private static func value(_ field: UInt32, of event: CGEvent) -> Int64 {
        CGEventField(rawValue: field).map(event.getIntegerValueField) ?? 0
    }
}

final class SwipeManager {
    static let shared = SwipeManager()

    private var swipeThreshold: Double { gesturesSettings.swipeThreshold }

    private var eventTap: CFMachPort?
    private var recognizer = SwipeRecognizer()
    private var lastDeviceCheck = Date.distantPast
    private var systemWakeUpObserver: AnyCancellable?

    // Logger.log is silent in release builds. To see why a swipe did nothing:
    // /usr/bin/log show --last 5m --predicate 'category == "swipe"'
    private let swipeLog = os.Logger(subsystem: "pl.wojciechkulik.FlashSpace", category: "swipe")

    private lazy var gesturesSettings = AppDependencies.shared.gesturesSettings
    private lazy var workspaceSettings = AppDependencies.shared.workspaceSettings
    private lazy var workspaceManager = AppDependencies.shared.workspaceManager
    private lazy var workspaceRepository = AppDependencies.shared.workspaceRepository
    private lazy var profilesRepository = AppDependencies.shared.profilesRepository
    private lazy var focusManager = AppDependencies.shared.focusManager

    func start() {
        guard eventTap == nil else {
            return Logger.log("SwipeManager is already started")
        }

        eventTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: NSEvent.EventTypeMask.gesture.rawValue | 1 << SystemSwipe.eventType,
            callback: { proxy, type, cgEvent, userInfo in
                SwipeManager.shared.eventHandler(
                    proxy: proxy,
                    eventType: type,
                    cgEvent: cgEvent,
                    userInfo: userInfo
                )
            },
            userInfo: nil
        )

        guard let eventTap else {
            // The Accessibility permission is missing, try again until it is granted
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                if gesturesSettings.enableSwipeGestures { start() }
            }
            return Logger.log("SwipeManager couldn't create event tap")
        }

        Logger.log("SwipeManager started")

        let runLoopSource = CFMachPortCreateRunLoopSource(nil, eventTap, 0)
        CFRunLoopAddSource(
            CFRunLoopGetCurrent(),
            runLoopSource,
            CFRunLoopMode.commonModes
        )
        CGEvent.tapEnable(tap: eventTap, enable: true)

        observeSystemWakeUp()
    }

    func stop() {
        guard let eventTap else { return }

        CGEvent.tapEnable(tap: eventTap, enable: false)
        CFRunLoopRemoveSource(
            CFRunLoopGetCurrent(),
            CFMachPortCreateRunLoopSource(nil, eventTap, 0),
            CFRunLoopMode.commonModes
        )
        CFMachPortInvalidate(eventTap)
        self.eventTap = nil

        systemWakeUpObserver?.cancel()
        systemWakeUpObserver = nil

        Logger.log("SwipeManager stopped")
    }

    func eventHandler(
        proxy: CGEventTapProxy,
        eventType: CGEventType,
        cgEvent: CGEvent,
        userInfo: UnsafeMutableRawPointer?
    ) -> Unmanaged<CGEvent>? {
        if eventType.rawValue == NSEvent.EventType.gesture.rawValue,
           let nsEvent = NSEvent(cgEvent: cgEvent) {
            handleGesture(nsEvent)
        } else if eventType.rawValue == SystemSwipe.eventType {
            // macOS puts a full-screen window in its own Space, and its own swipe goes there
            // while FlashSpace switches the workspace. Only one of them can win.
            // ponytail: regardless of the number of fingers, so a 3-finger system swipe
            // can't be used together with 4-finger actions. Count the touches if it's needed.
            if gesturesSettings.isHorizontalSwipeSet, SystemSwipe.isHorizontal(cgEvent) { return nil }
        } else if eventType == .tapDisabledByUserInput || eventType == .tapDisabledByTimeout {
            Logger.log("SwipeManager tap disabled \(eventType)")
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
        }

        return Unmanaged.passUnretained(cgEvent)
    }

    private func handleGesture(_ nsEvent: NSEvent) {
        guard gesturesSettings.isHorizontalSwipeSet || gesturesSettings.isVerticalSwipeSet else { return }

        let allTouches = nsEvent.allTouches()
        if allTouches.isEmpty { restoreTouchDevicesIfNeeded() }

        let touches = allTouches
            .filter { !$0.isResting && $0.phase != .ended && $0.phase != .cancelled }
            .compactMap { touch in
                (touch.identity as? NSObject).map {
                    SwipeRecognizer.Touch(
                        id: $0,
                        position: touch.normalizedPosition,
                        isNew: touch.phase == .began
                    )
                }
            }

        let swipe = recognizer.process(
            touches,
            at: nsEvent.timestamp,
            threshold: swipeThreshold,
            hasAction: { action(for: $0) != .none }
        )

        guard let swipe else { return }

        let workspace = workspaceManager.activeWorkspaceDetails?.name ?? "none"
        swipeLog.notice("\(swipe.fingers) fingers \(swipe.direction.rawValue, privacy: .public) from workspace: \(workspace, privacy: .public)")
        callAction(action(for: swipe))
    }

    private func restoreTouchDevicesIfNeeded() {
        guard Date().timeIntervalSince(lastDeviceCheck) > 1 else { return }

        lastDeviceCheck = Date()
        let restored = TouchDeviceRecovery.restoreForgottenDevices()
        if restored.isNotEmpty { swipeLog.notice("Restored \(restored.count) forgotten trackpad(s)") }
    }

    private func action(for swipe: SwipeRecognizer.Swipe) -> GestureAction {
        let isThreeFinger = swipe.fingers == 3

        return switch swipe.direction {
        case .left: isThreeFinger ? gesturesSettings.swipeLeft3FingerAction : gesturesSettings.swipeLeft4FingerAction
        case .right: isThreeFinger ? gesturesSettings.swipeRight3FingerAction : gesturesSettings.swipeRight4FingerAction
        case .up: isThreeFinger ? gesturesSettings.swipeUp3FingerAction : gesturesSettings.swipeUp4FingerAction
        case .down: isThreeFinger ? gesturesSettings.swipeDown3FingerAction : gesturesSettings.swipeDown4FingerAction
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func callAction(_ action: GestureAction) {
        let skipEmpty = workspaceSettings.skipEmptyWorkspacesOnSwitch
        let loop = workspaceSettings.loopWorkspaces

        switch action {
        case .none: break
        case .toggleSpaceControl: SpaceControl.toggle()
        case .showSpaceControl: SpaceControl.show()
        case .hideSpaceControl: SpaceControl.hide()
        case .nextWorkspace: workspaceManager.activateWorkspace(next: true, skipEmpty: skipEmpty, loop: loop)
        case .previousWorkspace: workspaceManager.activateWorkspace(next: false, skipEmpty: skipEmpty, loop: loop)
        case .mostRecentWorkspace: workspaceManager.activateRecentWorkspace()
        case .hideAllApps: workspaceManager.hideAll()
        case .hideUnassignedApps: workspaceManager.hideUnassignedApps()
        case .showUnassignedApps: workspaceManager.showUnassignedApps()
        case .focusLeft: focusManager.focusLeft()
        case .focusRight: focusManager.focusRight()
        case .focusUp: focusManager.focusUp()
        case .focusDown: focusManager.focusDown()
        case .focusNextApp: focusManager.nextWorkspaceApp()
        case .focusPreviousApp: focusManager.previousWorkspaceApp()
        case .focusNextWindow: focusManager.nextWorkspaceWindow()
        case .focusPreviousWindow: focusManager.previousWorkspaceWindow()
        case .activateWorkspace(let workspaceName):
            if let workspace = workspaceRepository.workspaces.first(where: { $0.name == workspaceName }) {
                workspaceManager.activateWorkspace(workspace, setFocus: true)
            }
        case .activateProfile(let profileName):
            if let profile = profilesRepository.profiles.first(where: { $0.name == profileName }) {
                profilesRepository.selectedProfile = profile
            }
        case .nextProfile:
            profilesRepository.activateNextProfile()
        case .previousProfile:
            profilesRepository.activatePreviousProfile()
        }
    }
}

extension SwipeManager {
    func restartAppIfNeeded() {
        guard gesturesSettings.restartAppOnWakeUp else { return }

        let task = Process()
        task.launchPath = "/usr/bin/open"
        task.arguments = ["-n", Bundle.main.bundlePath]
        task.launch()

        NSApp.terminate(self)
        exit(0)
    }

    private func observeSystemWakeUp() {
        systemWakeUpObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.restartAppIfNeeded() }
    }
}
