import CoreGraphics
import Foundation

struct RecordingZoomEvent: Sendable {
    enum Kind: Sendable { case click, move, release, scroll, reset }

    let time: Double
    let kind: Kind
    /// Normalized coordinates with a top-left origin, relative to the recorded area.
    let point: CGPoint?

    init(time: Double, kind: Kind, point: CGPoint? = nil) {
        self.time = time
        self.kind = kind
        self.point = point
    }
}

/// An immutable camera path, independent of capture and export queues.
struct RecordingZoomPlan: Sendable {
    private static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    private static let zoomIn = 0.35
    private static let zoomOut = 0.45
    private static let idle = 2.0
    private static let focusedSize = 1.0 / 1.6
    private static let smoothingStep = 0.025
    private static let settlingTime = smoothingStep * 4

    private struct SquareCrop: Equatable, Sendable {
        let x: CGFloat
        let y: CGFloat
        let size: CGFloat

        static let full = SquareCrop(x: 0, y: 0, size: 1)

        @inline(__always)
        var midX: CGFloat { x + size / 2 }

        @inline(__always)
        var midY: CGFloat { y + size / 2 }

        @inline(__always)
        var rect: CGRect {
            CGRect(x: x, y: y, width: size, height: size)
        }
    }

    private struct Keyframe: Sendable {
        let end: Double
        let source: SquareCrop
        let target: SquareCrop
        let followsCursor: Bool
    }

    private var keyframeTimes: [Double] = []
    private var keyframes: [Keyframe] = []
    private let duration: Double
    private(set) var hasZoom: Bool = false

    init(events: [RecordingZoomEvent], duration: Double) {
        self.duration = duration.isFinite ? max(0, duration) : 0
        guard self.duration > 0, !events.isEmpty else { return }

        // Preserve input order for a press/release or reset occurring at the same timestamp.
        var isSorted = true
        var lastTime = -Double.infinity
        for event in events {
            let time = event.time
            guard time >= 0, time < self.duration else { continue }
            if time < lastTime {
                isSorted = false
                break
            }
            lastTime = time
        }

        let limit = self.duration
        if isSorted {
            buildKeyframes(from: events.lazy.filter { $0.time >= 0 && $0.time < limit })
        } else {
            var ordered: [(offset: Int, event: RecordingZoomEvent)] = []
            ordered.reserveCapacity(events.count)
            for (offset, event) in events.enumerated() where event.time >= 0 && event.time < limit {
                ordered.append((offset, event))
            }
            ordered.sort {
                $0.event.time == $1.event.time ? $0.offset < $1.offset : $0.event.time < $1.event.time
            }
            buildKeyframes(from: ordered.lazy.map(\.event))
        }

        self.hasZoom = keyframes.contains { $0.source != .full || $0.target != .full }
    }

    private mutating func buildKeyframes<S: Sequence>(from events: S) where S.Element == RecordingZoomEvent {
        var focus: SquareCrop?
        var pressed = false
        var idleAt: Double?
        var lastInteraction = 0.0
        var followAfter = 0.0
        var focusReadyAt = 0.0

        for event in events {
            let active = focus != nil && (pressed || event.time < (idleAt ?? .infinity))
            switch event.kind {
            case .click, .scroll:
                guard let point = Self.validPoint(event.point) else { continue }
                // Avoid a zoom pulse with no time to enter and leave near the end of a clip.
                guard active || self.duration - event.time >= Self.zoomIn + Self.zoomOut + Self.settlingTime else { continue }
                let next = Self.focused(around: point)
                let current = plannedCrop(at: event.time)
                if active, let idleAt { removeTransitions(from: idleAt) }
                let far = active && current.size < 0.95 &&
                    max(abs(next.midX - current.midX), abs(next.midY - current.midY)) > 0.3
                if active, next == focus {
                    // Repeated scrolling/clicks refresh dwell without restarting the camera's entry.
                } else if far {
                    appendTransition(from: current, to: .full, at: event.time, over: Self.zoomOut)
                    transition(to: next, at: event.time + Self.zoomOut, over: Self.zoomIn)
                    followAfter = event.time + Self.zoomOut
                    focusReadyAt = followAfter + Self.zoomIn
                } else {
                    if !active || event.time >= focusReadyAt { focusReadyAt = event.time + Self.zoomIn }
                    appendTransition(from: current, to: next, at: event.time, over: focusReadyAt - event.time)
                    followAfter = event.time
                }
                focus = next
                pressed = pressed || event.kind == .click
                lastInteraction = event.time
                idleAt = pressed ? nil : event.time + Self.idle
                if let idleAt { transition(to: .full, at: idleAt, over: Self.zoomOut) }

            case .move:
                guard active, event.time >= followAfter, let point = Self.validPoint(event.point),
                      let previous = focus else { continue }
                let tolerance = previous.size * 0.12
                let dx = point.x - previous.midX
                let dy = point.y - previous.midY
                let center = CGPoint(
                    x: previous.midX + Self.outsideTolerance(dx, tolerance),
                    y: previous.midY + Self.outsideTolerance(dy, tolerance))
                let next = Self.focused(around: center)
                guard next != previous else { continue }
                let length = event.time < focusReadyAt ? focusReadyAt - event.time : 0.15
                transition(to: next, at: event.time, over: length, followsCursor: true)
                focus = next
                // Passive motion follows the camera but cannot postpone the deliberate-activity timeout.
                if let idleAt { transition(to: .full, at: idleAt, over: Self.zoomOut) }

            case .release:
                guard active, pressed else { continue }
                pressed = false
                lastInteraction = event.time
                idleAt = event.time + Self.idle
                transition(to: .full, at: event.time + Self.idle, over: Self.zoomOut)

            case .reset:
                transition(to: .full, at: event.time, over: Self.zoomOut)
                focus = nil
                pressed = false
                idleAt = nil
            }
        }

        // Use a quiet tail to finish at overview, without zooming out during a held drag.
        if focus != nil, !pressed, self.duration - lastInteraction >= Self.zoomOut + Self.settlingTime + 0.15 {
            let start = self.duration - Self.zoomOut - Self.settlingTime
            let current = plannedCrop(at: start)
            if current != .full {
                appendTransition(from: current, to: .full, at: start, over: Self.zoomOut)
            }
        }
    }

    func crop(at time: Double) -> CGRect {
        guard hasZoom, time.isFinite, time > 0 else { return Self.full }
        let clampedTime = min(time, duration)
        let position = clampedTime / Self.smoothingStep
        guard position.isFinite else {
            return plannedCrop(at: clampedTime).rect
        }
        let index = floor(position)
        guard index > 0 else { return Self.full }

        let t3 = min(index * Self.smoothingStep, duration)
        let count = keyframeTimes.count
        guard t3 >= keyframeTimes[0] else { return Self.full }

        let t0Raw = (index - 3) * Self.smoothingStep
        let t1Raw = (index - 2) * Self.smoothingStep
        let t2Raw = (index - 1) * Self.smoothingStep

        if t0Raw > 0 {
            let t0 = min(t0Raw, duration)
            var idx = upperBound(for: t0, lower: 0, upper: count)

            if idx > 0, idx == count || t3 < keyframeTimes[idx] {
                let frameIndex = idx - 1
                let frame = keyframes[frameIndex]
                if t0 >= frame.end {
                    return frame.target.rect
                }
                let start = keyframeTimes[frameIndex]
                let s0 = Self.evaluate(frame, start: start, at: t0)
                let s1 = Self.evaluate(frame, start: start, at: min(t1Raw, duration))
                let s2 = Self.evaluate(frame, start: start, at: min(t2Raw, duration))
                let s3 = Self.evaluate(frame, start: start, at: t3)
                return Self.blendSpline(u: CGFloat(position - index), s0, s1, s2, s3)
            }

            let s0 = evaluateCrop(at: t0, upperIndex: idx)
            let t1 = min(t1Raw, duration)
            idx = advanceKeyframeIndex(from: idx, to: t1)
            let s1 = evaluateCrop(at: t1, upperIndex: idx)
            let t2 = min(t2Raw, duration)
            idx = advanceKeyframeIndex(from: idx, to: t2)
            let s2 = evaluateCrop(at: t2, upperIndex: idx)
            idx = advanceKeyframeIndex(from: idx, to: t3)
            let s3 = evaluateCrop(at: t3, upperIndex: idx)
            return Self.blendSpline(u: CGFloat(position - index), s0, s1, s2, s3)
        }

        var idx = 0
        let s1: SquareCrop
        if t1Raw > 0 {
            idx = advanceKeyframeIndex(from: idx, to: t1Raw)
            s1 = evaluateCrop(at: t1Raw, upperIndex: idx)
        } else {
            s1 = .full
        }
        let s2: SquareCrop
        if t2Raw > 0 {
            idx = advanceKeyframeIndex(from: idx, to: t2Raw)
            s2 = evaluateCrop(at: t2Raw, upperIndex: idx)
        } else {
            s2 = .full
        }
        idx = advanceKeyframeIndex(from: idx, to: t3)
        let s3 = evaluateCrop(at: t3, upperIndex: idx)
        return Self.blendSpline(u: CGFloat(position - index), .full, s1, s2, s3)
    }

    @inline(__always)
    private static func blendSpline(u: CGFloat, _ s0: SquareCrop, _ s1: SquareCrop,
                                    _ s2: SquareCrop, _ s3: SquareCrop) -> CGRect {
        let u2 = u * u
        let u3 = u2 * u
        // A causal cubic B-spline keeps velocity and acceleration continuous across input events.
        // Its positive weights preserve the capture boundary, with only 50 ms of camera delay.
        let w1 = (3 * u3 - 6 * u2 + 4) / 6
        let w2 = (-3 * u3 + 3 * u2 + 3 * u + 1) / 6
        let w3 = u3 / 6
        var x = s0.x
        var y = s0.y
        var size = s0.size
        x += (s1.x - s0.x) * w1
        y += (s1.y - s0.y) * w1
        size += (s1.size - s0.size) * w1
        x += (s2.x - s0.x) * w2
        y += (s2.y - s0.y) * w2
        size += (s2.size - s0.size) * w2
        x += (s3.x - s0.x) * w3
        y += (s3.y - s0.y) * w3
        size += (s3.size - s0.size) * w3
        size = min(1, max(focusedSize, size))
        return CGRect(x: min(1 - size, max(0, x)), y: min(1 - size, max(0, y)), width: size, height: size)
    }

    @inline(__always)
    private func upperBound(for time: Double, lower startLower: Int, upper startUpper: Int) -> Int {
        var lower = startLower
        var upper = startUpper
        while lower < upper {
            let middle = lower + ((upper - lower) >> 1)
            if keyframeTimes[middle] <= time { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    @inline(__always)
    private func advanceKeyframeIndex(from start: Int, to time: Double) -> Int {
        let count = keyframeTimes.count
        var idx = start
        if idx < count, keyframeTimes[idx] <= time {
            idx += 1
            if idx < count, keyframeTimes[idx] <= time {
                idx += 1
                if idx < count, keyframeTimes[idx] <= time {
                    return upperBound(for: time, lower: idx + 1, upper: count)
                }
            }
        }
        return idx
    }

    @inline(__always)
    private func evaluateCrop(at time: Double, upperIndex: Int) -> SquareCrop {
        guard upperIndex > 0 else { return .full }
        let frameIndex = upperIndex - 1
        return Self.evaluate(keyframes[frameIndex], start: keyframeTimes[frameIndex], at: time)
    }

    @inline(__always)
    private static func evaluate(_ frame: Keyframe, start: Double, at time: Double) -> SquareCrop {
        guard time < frame.end else { return frame.target }
        let progress = CGFloat(max(0, min(1, (time - start) / (frame.end - start))))
        // Cursor following needs an immediate response; restarting an ease-in at 20 Hz loses the cursor.
        let weight = frame.followsCursor ? progress * (2 - progress) : progress * progress * (3 - 2 * progress)
        return SquareCrop(
            x: frame.source.x + (frame.target.x - frame.source.x) * weight,
            y: frame.source.y + (frame.target.y - frame.source.y) * weight,
            size: frame.source.size + (frame.target.size - frame.source.size) * weight)
    }

    private func plannedCrop(at time: Double) -> SquareCrop {
        guard time > 0, !keyframeTimes.isEmpty else { return .full }
        let count = keyframeTimes.count
        if keyframeTimes[count - 1] <= time {
            return Self.evaluate(keyframes[count - 1], start: keyframeTimes[count - 1], at: time)
        }
        guard count >= 2 else { return .full }
        if keyframeTimes[count - 2] <= time {
            return Self.evaluate(keyframes[count - 2], start: keyframeTimes[count - 2], at: time)
        }
        let upper = upperBound(for: time, lower: 0, upper: count - 2)
        return evaluateCrop(at: time, upperIndex: upper)
    }

    private mutating func transition(to target: SquareCrop, at time: Double, over length: Double,
                                     followsCursor: Bool = false) {
        guard time < duration else { return }
        let source = plannedCrop(at: time)
        appendTransition(from: source, to: target, at: time, over: length, followsCursor: followsCursor)
    }

    private mutating func appendTransition(from source: SquareCrop, to target: SquareCrop, at time: Double,
                                           over length: Double, followsCursor: Bool = false) {
        // Keep the previous transition intact before its interruption, including its original easing.
        removeTransitions(from: time)
        // A stop/reset near the last frame must not compress the normal animation into a flash.
        keyframeTimes.append(time)
        keyframes.append(Keyframe(end: time + length,
                                  source: source, target: target, followsCursor: followsCursor))
    }

    private mutating func removeTransitions(from time: Double) {
        while let last = keyframeTimes.last, last >= time {
            keyframeTimes.removeLast()
            keyframes.removeLast()
        }
    }

    private static func validPoint(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        return point
    }

    private static func focused(around point: CGPoint) -> SquareCrop {
        let size = focusedSize
        return SquareCrop(x: min(1 - size, max(0, point.x - size / 2)),
                          y: min(1 - size, max(0, point.y - size / 2)), size: size)
    }

    private static func outsideTolerance(_ distance: CGFloat, _ tolerance: CGFloat) -> CGFloat {
        if distance > tolerance { return distance - tolerance }
        if distance < -tolerance { return distance + tolerance }
        return 0
    }
}
