//
//  SwipeRecognizer.swift
//
//  Swipe detection without AppKit events, so recorded touches can be replayed in
//  Tests/SwipeRecognizer/main.swift.
//

import CoreGraphics
import Foundation

struct SwipeRecognizer {
    enum Direction: String { case left, right, up, down }

    struct Swipe: Equatable {
        let direction: Direction
        let fingers: Int
    }

    struct Touch {
        let id: AnyHashable
        let position: CGPoint
        /// The finger has just landed, so its id may be reused from a lifted finger
        var isNew = false
    }

    private static let fingerCounts = 3...4
    private static let maxPause: TimeInterval = 0.8
    /// Positions are normalized to the trackpad, which is wider than it is tall
    private static let trackpadAspectRatio = 1.6

    private var fingersDown: Set<AnyHashable> = []
    private var positions: [AnyHashable: CGPoint] = [:]
    private var distances: [AnyHashable: CGVector] = [:]
    private var isFinished = false
    private var lastTouch: TimeInterval = 0

    /// - Parameters:
    ///   - touches: all fingers on the trackpad, including the ones that are not moving
    ///   - hasAction: a swipe without an action doesn't finish the gesture. Fingers never move
    ///     in sync, so a 4-finger swipe looks like a 3-finger one until the last finger catches up.
    mutating func process(
        _ touches: [Touch],
        at time: TimeInterval,
        threshold: Double,
        hasAction: (Swipe) -> Bool
    ) -> Swipe? {
        // The gesture is over when all of its fingers are gone,
        // even if the event reporting an empty trackpad was missed.
        fingersDown.formIntersection(touches.filter { !$0.isNew }.map(\.id))
        if fingersDown.isEmpty || !isFinished && time - lastTouch > Self.maxPause {
            positions = [:]
            distances = [:]
            isFinished = false
        }
        lastTouch = time

        let isGesture = touches.count >= Self.fingerCounts.lowerBound

        for touch in touches {
            if isGesture, !touch.isNew, let previous = positions[touch.id] {
                distances[touch.id, default: CGVector()].dx += touch.position.x - previous.x
                distances[touch.id, default: CGVector()].dy += touch.position.y - previous.y
            }
            positions[touch.id] = touch.position
            if isGesture { fingersDown.insert(touch.id) }
        }

        guard isGesture else { return nil }
        guard !isFinished, let swipe = detectSwipe(threshold: threshold), hasAction(swipe) else { return nil }

        isFinished = true
        return swipe
    }

    private func detectSwipe(threshold: Double) -> Swipe? {
        let totalX = distances.values.reduce(0) { $0 + $1.dx } * Self.trackpadAspectRatio
        let totalY = distances.values.reduce(0) { $0 + $1.dy }
        let isHorizontal = abs(totalX) > abs(totalY)

        // Skip fingers that only rest on the trackpad, e.g. a thumb
        let minDistance = threshold / Double(Self.fingerCounts.upperBound + 2)
        let moved = distances.values
            .map { isHorizontal ? $0.dx : $0.dy }
            .filter { abs($0) > minDistance }
        let total = moved.reduce(0, +)

        guard Self.fingerCounts.contains(moved.count),
              abs(total) >= threshold,
              moved.allSatisfy({ ($0 > 0) == (total > 0) }) else { return nil }

        let direction: Direction = isHorizontal
            ? (total > 0 ? .right : .left)
            : (total > 0 ? .up : .down)

        return Swipe(direction: direction, fingers: moved.count)
    }
}
