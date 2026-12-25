//
//  WorkspaceManager.swift
//
//  Created by Wojciech Kulik on 19/01/2025.
//  Copyright © 2025 Wojciech Kulik. All rights reserved.
//
// swiftlint:disable file_length

import AppKit
import Combine

typealias DisplayName = String

struct ActiveWorkspace {
    let id: WorkspaceID
    let name: String
    let number: String?
    let symbolIconName: String?
    let display: DisplayName
}

// swiftlint:disable:next type_body_length
final class WorkspaceManager: ObservableObject {
    private struct HideAppsRequest {
        let workspace: Workspace
        let extraAppsToHide: [MacApp]
        let isFollowingFocus: Bool
    }

    @Published private(set) var activeWorkspaceDetails: ActiveWorkspace?

    private(set) var lastFocusedApp: [ProfileId: [WorkspaceID: MacApp]] = [:]
    private(set) var activeWorkspace: [DisplayName: Workspace] = [:]
    private(set) var mostRecentWorkspace: [DisplayName: Workspace] = [:]
    private(set) var lastWorkspaceActivation = Date.distantPast
    private(set) var workspaceActivationTimes: [WorkspaceID: Date] = [:]

    private var cancellables = Set<AnyCancellable>()
    private var observeFocusCancellable: AnyCancellable?
    private var appsHiddenManually: [WorkspaceID: [MacApp]] = [:]
    private var lastDeactivation: (app: NSRunningApplication, date: Date)?
    private let hideAgainSubject = PassthroughSubject<HideAppsRequest, Never>()

    private lazy var focusedWindowTracker = AppDependencies.shared.focusedWindowTracker

    private let workspaceRepository: WorkspaceRepository
    private let workspaceSettings: WorkspaceSettings
    private let profilesRepository: ProfilesRepository
    private let floatingAppsSettings: FloatingAppsSettings
    private let pictureInPictureManager: PictureInPictureManager
    private let workspaceTransitionManager: WorkspaceTransitionManager
    private let displayManager: DisplayManager

    init(
        workspaceRepository: WorkspaceRepository,
        settingsRepository: SettingsRepository,
        profilesRepository: ProfilesRepository,
        pictureInPictureManager: PictureInPictureManager,
        workspaceTransitionManager: WorkspaceTransitionManager,
        displayManager: DisplayManager
    ) {
        self.workspaceRepository = workspaceRepository
        self.profilesRepository = profilesRepository
        self.workspaceSettings = settingsRepository.workspaceSettings
        self.floatingAppsSettings = settingsRepository.floatingAppsSettings
        self.pictureInPictureManager = pictureInPictureManager
        self.workspaceTransitionManager = workspaceTransitionManager
        self.displayManager = displayManager

        PermissionsManager.shared.askForAccessibilityPermissions()
        observe()
    }

    private func observe() {
        hideAgainSubject
            .debounce(for: 0.2, scheduler: RunLoop.main)
            .sink { [weak self] in
                // Not after a swipe or a shortcut: the system can move focus by itself then,
                // e.g. its own swipe also runs when there is a full-screen window.
                guard let self, !($0.isFollowingFocus && focusedWindowTracker.followAppFocusedDuringSwitch())
                else { return }
                hideApps(in: $0.workspace, alsoHide: $0.extraAppsToHide)
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: .profileChanged)
            .sink { [weak self] _ in
                self?.activeWorkspace = [:]
                self?.mostRecentWorkspace = [:]
                self?.activeWorkspaceDetails = nil
            }
            .store(in: &cancellables)

        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                self?.activeWorkspace = [:]
                self?.mostRecentWorkspace = [:]
                self?.activeWorkspaceDetails = nil
            }
            .store(in: &cancellables)

        workspaceRepository.workspacesPublisher
            .sink { [weak self] workspaces in
                self?.updateWorkspaces(workspaces)
            }
            .store(in: &cancellables)

        observeFocus()
        observeHiding()
    }

    private func observeHiding() {
        let notifications = NSWorkspace.shared.notificationCenter

        notifications.publisher(for: NSWorkspace.didDeactivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] in self?.lastDeactivation = ($0, Date()) }
            .store(in: &cancellables)

        // These two come in any order, it's over once both are true: the app is hidden
        // and the system has focused another one.
        notifications.publisher(for: NSWorkspace.didHideApplicationNotification)
            .merge(with: notifications.publisher(for: NSWorkspace.didActivateApplicationNotification))
            .sink { [weak self] _ in self?.goBackIfWorkspaceWasHidden() }
            .store(in: &cancellables)
    }

    /// Hiding the last app of the active workspace leaves nothing in it, so the system brings up
    /// an app from somewhere else (often Finder). Go back to the previous workspace instead.
    private func goBackIfWorkspaceWasHidden() {
        guard !workspaceSettings.isPaused,
              // Only the app that was in front, not the ones hidden with "Hide Others"
              let (app, date) = lastDeactivation, Date().timeIntervalSince(date) < 0.5, app.isHidden,
              let (display, workspace) = activeWorkspace.first(where: { $0.value.apps.containsApp(app) })
        else { return }

        let runningApps = NSWorkspace.shared.runningRegularApps
        guard !runningApps.contains(where: { !$0.isHidden && workspace.apps.containsApp($0) }) else { return }

        lastDeactivation = nil

        // Without a workspace to go back to (e.g. after a restart on wake up), show the app again
        let recentWorkspace = mostRecentWorkspace[display]
            .flatMap { recent in runningApps.contains { recent.apps.containsApp($0) } ? recent : nil }
        Logger.log("HIDDEN: \(app.localizedName ?? ""), going back to: \(recentWorkspace?.name ?? "-")")
        // The app focused by the system isn't the user's choice, so don't keep it focused
        displayManager.trackDisplayFocus(on: display, for: app)
        activateWorkspace(recentWorkspace ?? workspace, setFocus: true)

        // Floating apps are covered instead of hidden. This puts it right behind the focused app.
        if floatingAppsSettings.floatingApps.containsApp(app) {
            app.unhide()
        }
    }

    private func observeFocus() {
        observeFocusCancellable = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .filter { $0.activationPolicy == .regular }
            .sink { [weak self] application in
                self?.invalidateInactiveWorkspaces()
                self?.rememberLastFocusedApp(application, retry: true)
            }
    }

    private func rememberLastFocusedApp(_ application: NSRunningApplication, retry: Bool) {
        guard application.display != nil else {
            if retry {
                Logger.log("Retrying to get display for \(application.localizedName ?? "")")
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if let frontmostApp = NSWorkspace.shared.frontmostApplication {
                        self.rememberLastFocusedApp(frontmostApp, retry: false)
                    }
                }
            } else {
                return Logger.log("Unable to get display for \(application.localizedName ?? "")")
            }
        }

        let focusedDisplay = DisplayName.current

        if let activeWorkspace = activeWorkspace[focusedDisplay], activeWorkspace.apps.containsApp(application) {
            updateLastFocusedApp(application.toMacApp, in: activeWorkspace)
            updateActiveWorkspace(activeWorkspace, on: [focusedDisplay])
        }

        displayManager.trackDisplayFocus(on: focusedDisplay, for: application)
    }

    private func updateWorkspaces(_ workspaces: [Workspace]) {
        let updatedWorkspaces = workspaces.reduce(into: [WorkspaceID: Workspace]()) { $0[$1.id] = $1 }

        for (display, workspace) in activeWorkspace {
            activeWorkspace[display] = updatedWorkspaces[workspace.id]
        }

        for (display, workspace) in mostRecentWorkspace {
            mostRecentWorkspace[display] = updatedWorkspaces[workspace.id]
        }
    }

    private func showApps(in workspace: Workspace, setFocus: Bool, on displays: Set<DisplayName>) {
        let regularApps = NSWorkspace.shared.runningRegularApps
        let floatingApps = floatingAppsSettings.floatingApps
        let hiddenApps = appsHiddenManually[workspace.id] ?? []
        var appsToShow = regularApps
            .filter { !hiddenApps.containsApp($0) }
            .filter {
                workspace.apps.containsApp($0) ||
                    floatingApps.containsApp($0) && $0.isOnAnyDisplay(displays) &&
                    !isAssignedElsewhere($0.toMacApp, than: workspace)
            }

        observeFocusCancellable = nil
        defer { observeFocus() }

        if setFocus {
            let toFocus = findAppToFocus(in: workspace, apps: appsToShow)

            // Make sure to raise the app that should be focused
            // as the last one
            if let toFocus {
                appsToShow.removeAll { $0 == toFocus }
                appsToShow.append(toFocus)
            }

            for app in appsToShow {
                Logger.log("SHOW: \(app.localizedName ?? "")")

                if app == toFocus || app.isHidden || app.isMinimized {
                    app.raise()
                }

                pictureInPictureManager.showPipAppIfNeeded(app: app)
                pictureInPictureManager.showCornerHiddenAppIfNeeded(app: app)
            }

            Logger.log("FOCUS: \(toFocus?.localizedName ?? "")")
            toFocus?.activate()
            centerCursorIfNeeded(in: toFocus?.frame)
        } else {
            // Raising a floating app that is already visible would cover the workspace
            for app in appsToShow where workspace.apps.containsApp(app) || app.isHidden || app.isMinimized {
                Logger.log("SHOW: \(app.localizedName ?? "")")
                app.raise()
            }
        }
    }

    private func hideApps(in workspace: Workspace, alsoHide appsToHide: [MacApp]) {
        let regularApps = NSWorkspace.shared.runningRegularApps
        let workspaceApps = workspace.apps + floatingAppsSettings.floatingApps
        let isAnyWorkspaceAppRunning = regularApps
            .contains { workspaceApps.containsApp($0) }
        let allAssignedApps = workspaceRepository.workspaces
            .flatMap(\.apps)
            .map(\.bundleIdentifier)
            .asSet
        let displays = workspace.displays

        let appsToHide = regularApps
            .filter {
                !$0.isHidden && !workspaceApps.containsApp($0) &&
                    (!workspaceSettings.keepUnassignedAppsOnSwitch || allAssignedApps.contains($0.bundleIdentifier ?? ""))
            }
            .filter { isAnyWorkspaceAppRunning || $0.bundleURL?.fileName != "Finder" }
            .filter { $0.isOnAnyDisplay(displays) || appsToHide.containsApp($0) }

        for app in appsToHide {
            Logger.log("HIDE: \(app.localizedName ?? "")")

            if !pictureInPictureManager.hideCornerHiddenAppIfNeeded(app: app),
               !pictureInPictureManager.hidePipAppIfNeeded(app: app) {
                app.hide()
            }
        }
    }

    private func findAppToFocus(
        in workspace: Workspace,
        apps: [NSRunningApplication]
    ) -> NSRunningApplication? {
        if workspace.appToFocus == nil {
            let displays = workspace.displays
            if let floatingEntry = displayManager.lastFocusedDisplay(where: {
                   let isFloating = floatingAppsSettings.floatingApps.contains($0.app) &&
                       !isAssignedElsewhere($0.app, than: workspace)
                   let isUnassigned = workspaceSettings.keepUnassignedAppsOnSwitch &&
                       !workspaceRepository.workspaces.flatMap(\.apps).contains($0.app)
                   return (isFloating || isUnassigned) && displays.contains($0.display)
               }),
               let runningApp = NSWorkspace.shared.runningApplications.find(floatingEntry.app),
               // Its last window could have been closed in the meantime
               runningApp.allWindows.isNotEmpty {
                return runningApp
            }
        }

        var appToFocus: NSRunningApplication?

        if workspace.appToFocus == nil {
            appToFocus = apps.find(lastFocusedApp[profilesRepository.selectedProfile.id, default: [:]][workspace.id])
        } else {
            appToFocus = apps.find(workspace.appToFocus)
        }

        let fallbackToLastApp = apps.findFirstMatch(with: workspace.apps.reversed())
        let fallbackToFinder = NSWorkspace.shared.runningApplications.first(where: \.isFinder)

        return appToFocus ?? fallbackToLastApp ?? fallbackToFinder
    }

    /// A floating app can also have its own workspace. Keeping it focused after leaving
    /// that workspace would put it on top of the new one, as if nothing was switched.
    private func isAssignedElsewhere(_ app: MacApp, than workspace: Workspace) -> Bool {
        !workspace.apps.contains(app) && workspaceRepository.workspaces.contains { $0.apps.contains(app) }
    }

    /// Going from a small window of a floating app to its main one (e.g. moving a page from
    /// Little Ardia) doesn't activate the app again, so the active workspace isn't updated.
    private func findWorkspaceOfFocusedFloatingApp(in workspaces: [Workspace]) -> Workspace? {
        // Right after a switch the previous app can still be the frontmost one
        guard Date().timeIntervalSince(lastWorkspaceActivation) > 0.5,
              let app = NSWorkspace.shared.frontmostApplication,
              floatingAppsSettings.floatingApps.containsApp(app),
              app.isStandardWindowFocused else { return nil }

        return workspaces.first { $0.apps.containsApp(app) }
    }

    /// The active workspace is unknown after a launch (e.g. a restart on wake up) until one of its apps
    /// gets focused, which never happens for floating apps. Apps from other workspaces are hidden,
    /// so the visible one tells which workspace is on the screen.
    private func findVisibleWorkspace(in workspaces: [Workspace]) -> Workspace? {
        let visibleApps = NSWorkspace.shared.runningRegularApps.filter { !$0.isHidden }.map(\.toMacApp)
        let floatingApps = floatingAppsSettings.floatingApps

        return workspaces.first { $0.apps.contains { visibleApps.contains($0) && !floatingApps.contains($0) } }
            ?? workspaces.first { $0.apps.contains { visibleApps.contains($0) } }
    }

    private func centerCursorIfNeeded(in frame: CGRect?) {
        guard workspaceSettings.centerCursorOnWorkspaceChange, let frame else { return }

        CGWarpMouseCursorPosition(CGPoint(x: frame.midX, y: frame.midY))
    }

    private func updateActiveWorkspace(_ workspace: Workspace, on displays: Set<DisplayName>) {
        lastWorkspaceActivation = Date()

        // Save the most recent workspace if it's not the current one
        for display in displays {
            if activeWorkspace[display]?.id != workspace.id {
                mostRecentWorkspace[display] = activeWorkspace[display]
            }
            activeWorkspace[display] = workspace
        }

        activeWorkspaceDetails = .init(
            id: workspace.id,
            name: workspace.name,
            number: workspaceRepository.workspaces
                .firstIndex { $0.id == workspace.id }
                .map { "\($0 + 1)" },
            symbolIconName: workspace.symbolIconName,
            display: workspace.displayForPrint
        )

        Integrations.runOnActivateIfNeeded(workspace: activeWorkspaceDetails!)
    }

    private func updateLastActivationTime(for workspace: Workspace) {
        workspaceActivationTimes[workspace.id] = Date()
    }

    private func openAppsIfNeeded(in workspace: Workspace) {
        guard workspace.openAppsOnActivation == true else { return }

        let runningBundleIds = NSWorkspace.shared.runningApplications
            .compactMap(\.bundleIdentifier)
            .asSet

        workspace.apps
            .filter {
                !runningBundleIds.contains($0.bundleIdentifier) &&
                    $0.autoOpen == true
            }
            .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleIdentifier) }
            .forEach { appUrl in
                Logger.log("Open App: \(appUrl)")

                let config = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.openApplication(at: appUrl, configuration: config) { _, error in
                    if let error {
                        Logger.log("Failed to open \(appUrl): \(error.localizedDescription)")
                    }
                }
            }
    }

    private func rememberHiddenApps(workspaceToActivate: WorkspaceID?) {
        guard !workspaceSettings.restoreHiddenAppsOnSwitch else {
            appsHiddenManually = [:]
            return
        }

        let hiddenApps = NSWorkspace.shared.runningRegularApps
            .filter { $0.isHidden || $0.isMinimized }

        for activeWorkspace in activeWorkspace.values {
            guard activeWorkspace.id != workspaceToActivate else { continue }

            appsHiddenManually[activeWorkspace.id] = []
        }

        for (display, activeWorkspace) in activeWorkspace {
            guard activeWorkspace.id != workspaceToActivate else { continue }

            let activeWorkspaceOtherDisplays = activeWorkspace.displays.subtracting([display])
            appsHiddenManually[activeWorkspace.id, default: []] += hiddenApps
                .filter {
                    activeWorkspace.apps.containsApp($0) &&
                        $0.isOnAnyDisplay([display]) && !$0.isOnAnyDisplay(activeWorkspaceOtherDisplays)
                }
                .map(\.toMacApp)
        }
    }

    /// In the dynamic mode a workspace is assigned to the displays where its apps are
    /// currently located. The app doesn't track windows moved between displays, so the
    /// displays must be resolved upon each activation. Otherwise, a workspace replaced
    /// on one display could stay visible on another one.
    private func findReplacedWorkspaces(
        activating workspace: Workspace,
        on displays: Set<DisplayName>
    ) -> Set<Workspace> {
        guard workspaceSettings.displayMode == .dynamic else { return [] }

        return activeWorkspace.values.asSet
            .filter { $0.id != workspace.id && !$0.displays.isDisjoint(with: displays) }
    }

    private func deactivateWorkspaces(_ workspaces: Set<Workspace>) {
        let replacedIds = workspaces.map(\.id).asSet
        let displaysToDeactivate = activeWorkspace.filter { replacedIds.contains($0.value.id) }

        for (display, workspace) in displaysToDeactivate {
            Logger.log("DEACTIVATE: \(workspace.name) on display: \(display)")
            mostRecentWorkspace[display] = workspace
            activeWorkspace.removeValue(forKey: display)
        }
    }

    private func deactivateActiveWorkspace(on display: DisplayName) {
        workspaceTransitionManager.showTransitionIfNeeded(for: nil, on: [display])
        rememberHiddenApps(workspaceToActivate: nil)

        if let activeWorkspace = activeWorkspace[display] {
            mostRecentWorkspace[display] = activeWorkspace
        }

        lastWorkspaceActivation = Date()
        activeWorkspaceDetails = nil
        activeWorkspace.removeValue(forKey: display)
    }
}

// MARK: - Workspace Actions
extension WorkspaceManager {
    func activateWorkspace(_ workspace: Workspace, setFocus: Bool) {
        guard !workspaceSettings.isPaused else {
            Logger.log("Workspace management is paused - skipping activation")
            return
        }

        let displays = workspace.displays

        Logger.log("")
        Logger.log("")
        Logger.log("WORKSPACE: \(workspace.name)")
        Logger.log("DISPLAYS: \(displays.joined(separator: ", "))")
        Logger.log("----")
        SpaceControl.hide()

        if workspace.isDynamic, workspace.displays.isEmpty,
           workspace.apps.isNotEmpty, workspace.openAppsOnActivation == true {
            Logger.log("No running apps in the workspace - launching apps")
            openAppsIfNeeded(in: workspace)

            if !workspaceSettings.activeWorkspaceOnFocusChange {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    self.activateWorkspace(workspace, setFocus: setFocus)
                }
            }
            return
        }

        guard displays.isNotEmpty else {
            Logger.log("No displays found for workspace: \(workspace.name) - skipping")
            return
        }

        focusedWindowTracker.stopTracking()
        defer { focusedWindowTracker.startTracking() }

        let replacedWorkspaces = findReplacedWorkspaces(activating: workspace, on: displays)
        let extraAppsToHide = replacedWorkspaces.flatMap(\.apps)

        workspaceTransitionManager.showTransitionIfNeeded(for: workspace, on: displays)

        rememberHiddenApps(workspaceToActivate: workspace.id)
        updateLastActivationTime(for: workspace)
        updateActiveWorkspace(workspace, on: displays)
        deactivateWorkspaces(replacedWorkspaces)
        openAppsIfNeeded(in: workspace)
        showApps(in: workspace, setFocus: setFocus, on: displays)
        hideApps(in: workspace, alsoHide: extraAppsToHide)
        runIntegrationAfterActivation(for: workspace)

        // Showing and hiding apps, as well as integration scripts, may take a while.
        // The system reports focus changes caused by these operations with a delay,
        // so the activation time is refreshed to make sure they are ignored.
        lastWorkspaceActivation = Date()

        // Some apps may not hide properly,
        // so we hide apps in the workspace after a short delay
        hideAgainSubject.send(.init(
            workspace: workspace,
            extraAppsToHide: extraAppsToHide,
            isFollowingFocus: !setFocus
        ))
    }

    private func runIntegrationAfterActivation(for workspace: Workspace) {
        let newWorkspace = ActiveWorkspace(
            id: workspace.id,
            name: workspace.name,
            number: workspaceRepository.workspaces
                .firstIndex { $0.id == workspace.id }
                .map { "\($0 + 1)" },
            symbolIconName: workspace.symbolIconName,
            display: workspace.displayForPrint
        )

        Integrations.runAfterActivationIfNeeded(workspace: newWorkspace)
    }

    func assignApps(_ apps: [MacApp], to workspace: Workspace) {
        for app in apps {
            workspaceRepository.deleteAppFromAllWorkspaces(app: app)
            workspaceRepository.addApp(to: workspace.id, app: app)
        }

        NotificationCenter.default.post(name: .appsListChanged, object: nil)
    }

    func assignApp(_ app: MacApp, to workspace: Workspace) {
        workspaceRepository.deleteAppFromAllWorkspaces(app: app)
        workspaceRepository.addApp(to: workspace.id, app: app)

        guard let targetWorkspace = workspaceRepository.findWorkspace(with: workspace.id) else { return }

        let isTargetWorkspaceActive = activeWorkspace.values
            .contains(where: { $0.id == workspace.id })

        updateLastFocusedApp(app, in: targetWorkspace)

        if workspaceSettings.changeWorkspaceOnAppAssign {
            activateWorkspace(targetWorkspace, setFocus: true)
        } else if !isTargetWorkspaceActive {
            NSWorkspace.shared.runningApplications
                .find(app)?
                .hide()
            AppDependencies.shared.focusManager.nextWorkspaceApp()
        }

        NotificationCenter.default.post(name: .appsListChanged, object: nil)
    }

    func hideAll() {
        guard let display = DisplayName.currentOptional else { return }

        focusedWindowTracker.stopTracking()
        defer { focusedWindowTracker.startTracking() }

        deactivateActiveWorkspace(on: display)

        let appsToHide = NSWorkspace.shared.runningApplications
            .regularVisibleApps(onDisplays: [display], excluding: [])
            .filter { !$0.isFinder }

        for app in appsToHide {
            Logger.log("CLEAN UP: \(app.localizedName ?? "")")
            app.hide()
        }

        if let finder = NSWorkspace.shared.runningApplications.first(where: \.isFinder) {
            finder.activate()
        }
    }

    func hideUnassignedApps() {
        guard let id = activeWorkspaceDetails?.id,
              let activeWorkspace = workspaceRepository.findWorkspace(with: id) else { return }

        let appsToHide = NSWorkspace.shared.runningApplications
            .regularVisibleApps(onDisplays: activeWorkspace.displays, excluding: activeWorkspace.apps)

        for app in appsToHide {
            Logger.log("CLEAN UP: \(app.localizedName ?? "")")

            if !pictureInPictureManager.hidePipAppIfNeeded(app: app) {
                app.hide()
            }
        }
    }

    /// Apps without a workspace stay open when it changes, but the workspace covers them.
    /// Unlike `showUnassignedApps` this doesn't leave the workspace or show hidden apps.
    func toggleAppsOutsideWorkspaces() {
        let assignedApps = workspaceRepository.workspaces.flatMap(\.apps)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let owners = (windows as? [[String: Any]] ?? [])
            .filter { $0[kCGWindowLayer as String] as? Int == 0 && $0[kCGWindowAlpha as String] as? Double != 0 }
            .compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }
            .compactMap(NSRunningApplication.init(processIdentifier:))
            // Includes apps without a Dock icon, e.g. clipboard managers
            .filter { $0.activationPolicy != .prohibited }

        switch WindowLayers.toggle(owners, isOutside: { !assignedApps.containsApp($0) }) {
        case .showOutside(let apps):
            Logger.log("SHOW OUTSIDE: \(apps.compactMap(\.localizedName))")
            apps.forEach { $0.raiseAllWindows() }
            apps.last?.focus()
        case .backToWorkspace(let app):
            Logger.log("BACK TO WORKSPACE: \(app.localizedName ?? "")")
            app.raise()
            app.focus()
        case .nothing:
            Logger.log("NOTHING OUTSIDE WORKSPACES")
        }
    }

    func showUnassignedApps() {
        guard let display = DisplayName.currentOptional else { return }

        Logger.log("")
        Logger.log("")
        Logger.log("SHOW UNASSIGNED APPS")

        let allWorkspacesApps = workspaceRepository.workspaces.flatMap(\.apps)
        let unassignedApps = NSWorkspace.shared.runningApplications
            .regularApps(onDisplays: [display], excluding: allWorkspacesApps)
        let appsToHide = NSWorkspace.shared.runningApplications
            .regularVisibleApps(onDisplays: [display], excluding: unassignedApps.map(\.toMacApp))

        focusedWindowTracker.stopTracking()
        defer { focusedWindowTracker.startTracking() }

        deactivateActiveWorkspace(on: display)

        for app in unassignedApps {
            Logger.log("SHOW UNASSIGNED: \(app.localizedName ?? "")")
            app.raise()
        }

        for app in appsToHide {
            if unassignedApps.isNotEmpty || !app.isFinder {
                Logger.log("HIDE ASSIGNED: \(app.localizedName ?? "")")

                if !pictureInPictureManager.hidePipAppIfNeeded(app: app) {
                    app.hide()
                }
            }
        }

        (unassignedApps.first ?? NSWorkspace.shared.runningApplications.first(where: \.isFinder))?
            .activate()
    }

    func activateWorkspace(next: Bool, skipEmpty: Bool, loop: Bool) {
        let screen = workspaceSettings.switchWorkspaceOnCursorScreen
            ? displayManager.getCursorScreen()
            : DisplayName.currentOptional

        guard let screen else { return }

        var workspacesToLoop = workspaceRepository.workspaces

        if !workspaceSettings.loopWorkspacesOnAllDisplays {
            workspacesToLoop = workspacesToLoop
                .filter { $0.displays.contains(screen) }
        }

        if !next {
            workspacesToLoop = workspacesToLoop.reversed()
        }

        guard let activeWorkspace = findWorkspaceOfFocusedFloatingApp(in: workspacesToLoop)
            ?? activeWorkspace[screen]
            ?? findVisibleWorkspace(in: workspacesToLoop)
            ?? workspacesToLoop.first else { return }

        let nextWorkspaces = workspacesToLoop
            .drop(while: { $0.id != activeWorkspace.id })
            .dropFirst()

        var selectedWorkspace = nextWorkspaces.first ?? (loop ? workspacesToLoop.first : nil)

        if skipEmpty {
            let runningApps = NSWorkspace.shared.runningRegularApps
                .compactMap(\.bundleIdentifier)
                .asSet

            selectedWorkspace = (nextWorkspaces + (loop ? workspacesToLoop : []))
                .drop(while: { $0.apps.allSatisfy { !runningApps.contains($0.bundleIdentifier) } })
                .first
        }

        guard let selectedWorkspace, selectedWorkspace.id != activeWorkspace.id else { return }

        activateWorkspace(selectedWorkspace, setFocus: true)
    }

    func activateRecentWorkspace() {
        guard let screen = displayManager.getCursorScreen(),
              let mostRecentWorkspace = mostRecentWorkspace[screen]
        else { return }

        activateWorkspace(mostRecentWorkspace, setFocus: true)
    }

    func activateWorkspaceIfActive(_ workspaceId: WorkspaceID) {
        guard activeWorkspace.values.contains(where: { $0.id == workspaceId }) else { return }
        guard let updatedWorkspace = workspaceRepository.findWorkspace(with: workspaceId) else { return }

        activateWorkspace(updatedWorkspace, setFocus: false)
    }

    func updateLastFocusedApp(_ app: MacApp, in workspace: Workspace) {
        lastFocusedApp[profilesRepository.selectedProfile.id, default: [:]][workspace.id] = app
    }

    func invalidateInactiveWorkspaces() {
        guard workspaceSettings.displayMode == .dynamic else { return }

        activeWorkspace = activeWorkspace.filter { display, workspace in
            let isValid = workspace.displays.contains(display)
            if !isValid {
                Logger.log("Invalidating workspace: \(workspace.name) on display: \(display)")
            }
            return isValid
        }
    }

    func pauseWorkspaceManagement() {
        guard !workspaceSettings.isPaused else { return }

        Logger.log("Pausing workspace management")
        workspaceSettings.isPaused = true
        focusedWindowTracker.stopTracking()
    }

    func resumeWorkspaceManagement() {
        guard workspaceSettings.isPaused else { return }

        Logger.log("Resuming workspace management")
        workspaceSettings.isPaused = false
        focusedWindowTracker.startTracking()
    }

    func togglePauseWorkspaceManagement() {
        if workspaceSettings.isPaused {
            resumeWorkspaceManagement()
        } else {
            pauseWorkspaceManagement()
        }
    }
}
