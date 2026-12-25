// Run from the repository root:
// swiftc FlashSpace/Features/FloatingApps/WindowLayers.swift Tests/WindowLayers/main.swift -o /tmp/layers-test && /tmp/layers-test

import Foundation

var failures = 0
func check(_ name: String, _ windows: [String], _ expected: WindowLayers<String>) {
    let actual = WindowLayers.toggle(windows) { !["Rex", "Dia"].contains($0) }
    if actual != expected { failures += 1 }
    print(actual == expected ? "ok  " : "FAIL", name, actual == expected ? "" : "got \(actual), expected \(expected)")
}

check("covered apps come to the front, the last used one on top",
      ["Rex", "Rex", "Settings", "Claude", "Grok Bot"], .showOutside(["Grok Bot", "Claude", "Settings"]))
check("an app with many windows is raised once",
      ["Rex", "Finder", "Claude", "Finder"], .showOutside(["Claude", "Finder"]))
check("pressed again, the workspace comes back",
      ["Settings", "Claude", "Grok Bot", "Rex", "Rex"], .backToWorkspace("Rex"))
check("a floating app with its own workspace stays behind",
      ["Rex", "Dia", "Claude"], .showOutside(["Claude"]))
check("goes back to the active workspace, not to Dia behind it",
      ["Claude", "Rex", "Dia"], .backToWorkspace("Rex"))
check("only the workspace is open", ["Rex"], .nothing)
check("no workspace to go back to", ["Claude", "Finder"], .nothing)
check("no windows", [], .nothing)

exit(failures == 0 ? 0 : 1)
