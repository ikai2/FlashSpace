// Run from the repository root:
// swiftc FlashSpace/Features/Gestures/SwipeRecognizer.swift Tests/SwipeRecognizer/main.swift -o /tmp/swipe-test && /tmp/swipe-test

import Foundation

typealias Swipe = SwipeRecognizer.Swipe
typealias Frame = [Int: (x: Double, y: Double)]

/// Fingers move `dx` in 20 steps; `lag` delays a finger by that many steps.
func swipe(_ dx: [Double], dy: Double = 0, lag: [Int] = [], ids: Int = 0, lift: Bool = true) -> [Frame] {
    var frames = (0...30).map { step in
        Dictionary(uniqueKeysWithValues: dx.enumerated().map { finger, distance in
            let delay = finger < lag.count ? lag[finger] : 0
            let progress = Double(min(max(step - delay, 0), 20)) / 20
            return (ids + finger, (0.5 + distance * progress, 0.5 + dy * progress))
        })
    }
    if lift { frames.append([:]) }
    return frames
}

func run(_ frames: [Frame], only fingers: Set<Int> = [4]) -> [Swipe] {
    var recognizer = SwipeRecognizer()
    return frames.enumerated().compactMap { index, frame in
        recognizer.process(
            frame.map { .init(id: $0.key, position: CGPoint(x: $0.value.x, y: $0.value.y)) },
            at: Double(index) * 0.01,
            threshold: 0.2,
            hasAction: { fingers.contains($0.fingers) }
        )
    }
}

var failures = 0
func check(_ name: String, _ actual: [Swipe], _ expected: [Swipe]) {
    let passed = actual == expected
    if !passed { failures += 1 }
    print(passed ? "ok  " : "FAIL", name, passed ? "" : "got \(actual), expected \(expected)")
}

let left4 = Swipe(direction: .left, fingers: 4)
let right4 = Swipe(direction: .right, fingers: 4)
let left3 = Swipe(direction: .left, fingers: 3)
let left = Array(repeating: -0.25, count: 4)

check("4 fingers in sync", run(swipe(left)), [left4])
check("4 fingers, right", run(swipe(left.map { -$0 })), [right4])
check("last finger starts late", run(swipe(left, lag: [0, 0, 0, 10])), [left4])
check("last finger moves less", run(swipe([-0.25, -0.25, -0.25, -0.05])), [left4])
check("resting thumb jitters", run(swipe(left + [0.004])), [left4])
check("two swipes in a row", run(swipe(left) + swipe(left, ids: 10)), [left4, left4])
check("lift event missed", run(swipe(left, lift: false) + swipe(left, ids: 10)), [left4, left4])
check("holding after a swipe", run(swipe(left, lift: false) + swipe(left)), [left4])
check("3-finger drag with 4-finger actions", run(swipe([-0.4, -0.4, -0.4])), [])
check("3-finger drag with a resting thumb", run(swipe([-0.4, -0.4, -0.4, 0.004])), [])
check("3 fingers with 3-finger actions", run(swipe([-0.25, -0.25, -0.25]), only: [3]), [left3])
check("vertical swipe with drift", run(swipe(left.map { $0 / 3 }, dy: 0.5), only: []), [])
check("pinch", run(swipe([-0.2, -0.2, 0.2, 0.2])), [])
check("scroll with two of the fingers of a gesture", run([
    [0: (0.5, 0.5), 1: (0.5, 0.5), 2: (0.5, 0.5), 3: (0.5, 0.5)],
    [0: (0.5, 0.5), 1: (0.5, 0.5)],
    [0: (0.1, 0.5), 1: (0.1, 0.5)],
    [0: (0.1, 0.5), 1: (0.1, 0.5), 2: (0.1, 0.5), 3: (0.1, 0.5)]
].map { $0 as Frame }, only: [3, 4]), [])
check("2-finger scroll", run(swipe([-0.5, -0.5])), [])

exit(failures == 0 ? 0 : 1)
