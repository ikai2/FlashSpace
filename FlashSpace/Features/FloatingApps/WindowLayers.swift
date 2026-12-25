//
//  WindowLayers.swift
//
//  Decides what the "Toggle Apps Outside Workspaces" shortcut does, without AppKit,
//  so it can be tested in Tests/WindowLayers/main.swift.
//

enum WindowLayers<App: Hashable> {
    /// In the order of raising, the last one gets the focus
    case showOutside([App])
    case backToWorkspace(App)
    case nothing

    /// - Parameters:
    ///   - windows: owners of the visible windows, from front to back
    ///   - isOutside: true for apps that don't belong to any workspace
    static func toggle(_ windows: [App], isOutside: (App) -> Bool) -> Self {
        guard let front = windows.first else { return .nothing }

        if isOutside(front) {
            return windows.first { !isOutside($0) }.map(Self.backToWorkspace) ?? .nothing
        }

        var seen = Set<App>()
        let outside = windows.filter { isOutside($0) && seen.insert($0).inserted }
        return outside.isEmpty ? .nothing : .showOutside(outside.reversed())
    }
}

extension WindowLayers: Equatable {}
