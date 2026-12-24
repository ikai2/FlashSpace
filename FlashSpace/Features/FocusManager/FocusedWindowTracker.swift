//
//  FocusedWindowTracker.swift
//
//  Created by Wojciech Kulik on 20/01/2025.
//  Copyright © 2025 Wojciech Kulik. All rights reserved.
//

import AppKit
import Combine

final class FocusedWindowTracker {
    private var cancellables = Set<AnyCancellable>()

    private let workspaceRepository: WorkspaceRepository
    private let workspaceManager: WorkspaceManager
    private let settingsRepository: SettingsRepository
    private let pictureInPictureManager: PictureInPictureManager

    init(
        workspaceRepository: WorkspaceRepository,
        workspaceManager: WorkspaceManager,
        settingsRepository: SettingsRepository,
        pictureInPictureManager: PictureInPictureManager
    ) {
        self.workspaceRepository = workspaceRepository
        self.workspaceManager = workspaceManager
        self.settingsRepository = settingsRepository
        self.pictureInPictureManager = pictureInPictureManager

        activateWorkspaceForFocusedApp(force: true)
    }

    func startTracking() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .filter { $0.activationPolicy == .regular }
            .removeDuplicates()
            .sink { [weak self] app in
                self?.activeApplicationChanged(app, force: false)
                self?.autoAssignAppToWorkspaceIfNeeded(app)
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .profileChanged)
            .sink { [weak self] _ in self?.activateWorkspaceForFocusedApp() }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .delay(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.activateWorkspaceForFocusedApp(force: true) }
            .store(in: &cancellables)
    }

    func stopTracking() {
        cancellables.removeAll()
    }

    /// Focus changes right after a switch are ignored, because the switch itself causes some.
    /// An app that is still in front once the switch is over was picked by the user (e.g. with
    /// two quick shortcuts of an app switcher), so its workspace is activated instead of hiding it.
    /// Returns true if that happened.
    func followAppFocusedDuringSwitch() -> Bool {
        guard followsFocus, let app = NSWorkspace.shared.frontmostApplication,
              // Never hidden, so there is nothing to fix
              !settingsRepository.floatingAppsSettings.floatingApps.containsApp(app),
              // A hidden browser comes back by itself when automatic Picture in Picture starts
              !app.supportsPictureInPicture else { return false }

        let lastActivation = workspaceManager.lastWorkspaceActivation
        activateWorkspace(for: app)
        return workspaceManager.lastWorkspaceActivation != lastActivation
    }

    private var followsFocus: Bool {
        let settings = settingsRepository.workspaceSettings
        return settings.activeWorkspaceOnFocusChange &&
            (!settings.autoAssignAppsToWorkspaces || !settings.autoAssignAlreadyAssignedApps)
    }

    private func activateWorkspaceForFocusedApp(force: Bool = false) {
        DispatchQueue.main.async {
            guard let activeApp = NSWorkspace.shared.frontmostApplication else { return }

            self.activeApplicationChanged(activeApp, force: force)
        }
    }

    private func activeApplicationChanged(_ app: NSRunningApplication, force: Bool) {
        guard force || followsFocus, !app.isDesktop else { return }

        // Skip if the workspace was activated recently
        guard Date().timeIntervalSince(workspaceManager.lastWorkspaceActivation) > 0.2 else { return }

        guard settingsRepository.floatingAppsSettings.floatingApps.containsApp(app) else {
            return activateWorkspace(for: app)
        }

        // Small windows of a floating app can be used in any workspace, but its main window
        // belongs to the workspace of the app, if there is one. Opening a link focuses the app
        // before its small window is ready, so wait a moment. The app is never hidden, therefore
        // its window is already visible at this point.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, app.isActive, app.isStandardWindowFocused,
                  // Skip if the workspace was switched in the meantime
                  Date().timeIntervalSince(workspaceManager.lastWorkspaceActivation) > 0.3 else { return }

            activateWorkspace(for: app)
        }
    }

    private func activateWorkspace(for app: NSRunningApplication) {
        let pipSettings = settingsRepository.pictureInPictureSettings
        let activeWorkspaces = workspaceManager.activeWorkspace.values

        workspaceManager.invalidateInactiveWorkspaces()

        // Find the workspace that contains the app.
        // The same app can be in multiple workspaces, the highest priority has the one
        // from the active workspace.
        guard let workspace = (activeWorkspaces + workspaceRepository.workspaces)
            .first(where: { $0.apps.containsApp(app) }) else { return }

        // Skip if the workspace is already active
        guard activeWorkspaces.count(where: { $0.id == workspace.id }) < workspace.displays.count else { return }

        // Skip if the focused window is in Picture in Picture mode
        guard !pipSettings.enablePictureInPictureSupport ||
            !app.supportsPictureInPicture ||
            app.focusedWindow?.isPictureInPicture(bundleId: app.bundleIdentifier) != true else { return }

        let activate = { [self] in
            Logger.log("")
            Logger.log("")
            Logger.log("Activating workspace for app: \(workspace.name)")
            workspaceManager.updateLastFocusedApp(app.toMacApp, in: workspace)
            workspaceManager.activateWorkspace(workspace, setFocus: false)
            app.activate()

            // Restore the app if it was hidden
            if pipSettings.enablePictureInPictureSupport, app.supportsPictureInPicture {
                pictureInPictureManager.restoreAppIfNeeded(app: app)
            }
        }

        if workspace.isDynamic, workspace.displays.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) {
                activate()
            }
        } else {
            activate()
        }
    }

    private func autoAssignAppToWorkspaceIfNeeded(_ app: NSRunningApplication) {
        guard settingsRepository.workspaceSettings.autoAssignAppsToWorkspaces else { return }

        // Skip if the app is floating
        guard !settingsRepository.floatingAppsSettings.floatingApps.containsApp(app) else { return }

        let workspaceWithApp = workspaceRepository.workspaces.first { $0.apps.containsApp(app) }

        // Skip if the app is already assigned to a workspace
        guard settingsRepository.workspaceSettings.autoAssignAlreadyAssignedApps ||
            workspaceWithApp == nil else { return }

        // Assign the app to the active workspace on the same display, or to the first active workspace if there is no active
        // workspace on the same display
        let display = DisplayName.current
        let activeWorkspaces = workspaceManager.activeWorkspace.values
        var activeWorkspace = activeWorkspaces.first { $0.displays.contains(display) }
            ?? activeWorkspaces.first

        if settingsRepository.workspaceSettings.displayMode == .dynamic,
           workspaceManager.activeWorkspace.isEmpty,
           activeWorkspace == nil {
            activeWorkspace = workspaceRepository.workspaces.first
        }

        if let activeWorkspace, activeWorkspace.id != workspaceWithApp?.id {
            workspaceManager.assignApp(app.toMacApp, to: activeWorkspace)
        }
    }
}
