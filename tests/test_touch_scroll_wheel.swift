// Pure Swift: no UIKit, CoreGraphics, or Apple SDK required.
// swiftc ios/Henge/TouchScrollWheel.swift tests/test_touch_scroll_wheel.swift \
//   -o /tmp/henge-touch-scroll-test && /tmp/henge-touch-scroll-test

@main
struct TouchScrollWheelTests {
    typealias Delta = TouchScrollWheel.Delta
    typealias Contact = TouchScrollWheel.Contact

    static func pair(_ x: Double = 0, _ y: Double = 0, ids: (Int, Int) = (1, 2)) -> [Contact] {
        [Contact(id: ids.0, x: x - 20, y: y), Contact(id: ids.1, x: x + 20, y: y)]
    }

    static func expect(_ actual: Delta, _ wheel: Int = 0, _ pan: Int = 0, _ name: String) {
        precondition(actual == Delta(wheel: wheel, pan: pan),
                     "\(name): got wheel \(actual.wheel), pan \(actual.pan); expected \(wheel), \(pan)")
    }

    static func path(_ points: [(Double, Double)], speed: Double = 1,
                     reversed: Bool = false) -> Delta {
        var converter = TouchScrollWheel()
        var wheel = 0, pan = 0
        for (x, y) in points {
            let delta = converter.update(contacts: pair(x, y), speed: speed, reversed: reversed)
            wheel += delta.wheel
            pan += delta.pan
        }
        return Delta(wheel: wheel, pan: pan)
    }

    static func subdivide(_ points: [(Double, Double)], pieces: Int) -> [(Double, Double)] {
        var result = [points[0]]
        for (a, b) in zip(points, points.dropFirst()) {
            for i in 1...pieces {
                let fraction = Double(i) / Double(pieces)
                result.append((a.0 + (b.0 - a.0) * fraction,
                               a.1 + (b.1 - a.1) * fraction))
            }
        }
        return result
    }

    static func main() {
        var converter = TouchScrollWheel()
        expect(converter.update(contacts: pair()), 0, 0, "first sample is an anchor")
        expect(converter.update(contacts: pair(0, 5)), 0, 0, "tap-sized motion")
        expect(converter.update(contacts: pair(0, 6)), 0, 0, "slop boundary")
        precondition(!converter.isScrolling)
        expect(converter.update(contacts: pair(0, 6.5)), 0, 0, "subpixel activation")
        precondition(converter.isScrolling, "activation must suppress taps before the first wheel unit")

        converter.reset()
        _ = converter.update(contacts: pair())
        for y in 1...29 {
            expect(converter.update(contacts: pair(0, Double(y))), 0, 0, "slow drag \(y)")
        }
        expect(converter.update(contacts: pair(0, 30)), 1, 0, "small moves accumulate after 6-point slop")
        for _ in 0..<100 {
            expect(converter.update(contacts: pair(0, 30)), 0, 0, "stationary fingers produce no momentum")
        }
        print("ok: slop, fractional accumulation, no inertia")

        let straight = [(0.0, 0.0), (0.0, 102.0)]
        expect(path(straight), 4, 0, "one long callback retains excess travel")
        for pieces in [2, 3, 17, 102, 1000] {
            precondition(path(subdivide(straight, pieces: pieces)) == path(straight),
                         "vertical subdivision \(pieces) changes total scroll")
        }
        let diagonal = [(0.0, 0.0), (60.0, 80.0)]
        expect(path(diagonal, speed: 1.75), 5, -4, "diagonal displacement and non-integral speed")
        for pieces in [2, 19, 1000] {
            precondition(path(subdivide(diagonal, pieces: pieces), speed: 1.75) == path(diagonal, speed: 1.75))
        }
        // Preserve the same piecewise-linear path, including a turn before slop
        // is crossed and a reversal after activation.
        let turning = [(0.0, 0.0), (2.0, 0.0), (2.0, 8.0), (26.0, 8.0), (26.0, -40.0)]
        for pieces in [2, 7, 31] {
            precondition(path(subdivide(turning, pieces: pieces)) == path(turning),
                         "turning path subdivision \(pieces) changes total scroll")
        }
        print("ok: callback subdivision preserves straight, diagonal, and turning paths")

        expect(path([(0, 0), (0, -30)]), -1, 0, "upward drag gives HID wheel down")
        expect(path([(0, 0), (30, 0)]), 0, -1, "rightward drag gives HID pan left")
        expect(path([(0, 0), (-30, 0)]), 0, 1, "leftward drag gives HID pan right")
        expect(path(diagonal, speed: 1.75, reversed: true), -5, 4, "reverse flips both axes")
        expect(path(straight, speed: 0.25), 1, 0, "minimum speed")
        expect(path(straight, speed: 2), 8, 0, "double speed")
        expect(path(straight, speed: 3), 12, 0, "maximum speed")
        converter.reset()
        _ = converter.update(contacts: pair())
        _ = converter.update(contacts: pair(0, 6))
        _ = converter.update(contacts: pair(0, 7))
        expect(converter.update(contacts: pair(12, 7)), 0, 0, "half horizontal unit")
        expect(converter.update(contacts: pair(12, 31)), 1, 0, "vertical cannot consume horizontal remainder")
        expect(converter.update(contacts: pair(24, 31)), 0, -1, "horizontal remainder survives vertical movement")
        expect(path([(0, 0), (0, 36), (0, 6)]), 0, 0, "physical reversal cancels emitted travel")
        print("ok: signs, speed, independent axes, reversal")

        for interruption in 0..<5 {
            converter.reset()
            _ = converter.update(contacts: pair())
            _ = converter.update(contacts: pair(0, 20)) // 14 points, no detent yet.
            switch interruption {
            case 0: converter.reset() // cancellation or explicit end
            case 1: _ = converter.update(contacts: [])
            case 2: _ = converter.update(contacts: [Contact(id: 1, x: 0, y: 20)])
            case 3: _ = converter.update(contacts: pair(0, 20) + [Contact(id: 3, x: 0, y: 20)])
            default: _ = converter.update(contacts: pair(0, 20, ids: (1, 1)))
            }
            precondition(!converter.isScrolling)
            expect(converter.update(contacts: pair(0, 100)), 0, 0, "fresh gesture after interruption")
            expect(converter.update(contacts: pair(0, 120)), 0, 0, "old fraction must not carry across interruption")
            expect(converter.update(contacts: pair(0, 130)), 1, 0, "new gesture remains usable")
        }
        converter.reset()
        _ = converter.update(contacts: pair())
        _ = converter.update(contacts: pair(0, 20))
        expect(converter.update(contacts: pair(0, 1000, ids: (1, 3))), 0, 0, "identity change reanchors")
        precondition(!converter.isScrolling)
        expect(converter.update(contacts: pair(0, 1020, ids: (1, 3))), 0, 0, "identity change clears fractions")
        expect(converter.update(contacts: pair(0, 1030, ids: (1, 3)).reversed().map { $0 }), 1, 0,
               "contact array order does not change identity")
        print("ok: cancellation, end, count, and identity changes clear state")

        for invalid in [Double.nan, Double.infinity, -Double.infinity, 0, -1, 0.24, 3.01] {
            converter.reset()
            _ = converter.update(contacts: pair())
            _ = converter.update(contacts: pair(0, 20))
            expect(converter.update(contacts: pair(0, 30), speed: invalid), 0, 0, "invalid speed")
            precondition(!converter.isScrolling)
            expect(converter.update(contacts: pair(0, 100)), 0, 0, "valid setting starts afresh")
            expect(converter.update(contacts: pair(0, 120)), 0, 0, "invalid setting discarded old fraction")
        }
        for invalid in [Double.nan, Double.infinity, -Double.infinity, Double.greatestFiniteMagnitude] {
            converter.reset()
            _ = converter.update(contacts: pair())
            _ = converter.update(contacts: pair(0, 20))
            expect(converter.update(contacts: pair(invalid, 20)), 0, 0, "invalid/overflowing coordinate")
            precondition(!converter.isScrolling)
        }
        converter.reset()
        _ = converter.update(contacts: pair())
        _ = converter.update(contacts: pair(0, 20))
        expect(converter.update(contacts: pair(0, 30), speed: 2), 0, 0, "speed change reanchors")
        expect(converter.update(contacts: pair(0, 48), speed: 2), 1, 0, "new speed after slop")
        expect(converter.update(contacts: pair(0, 50), speed: 2, reversed: true), 0, 0, "direction setting reanchors")
        expect(converter.update(contacts: pair(0, 68), speed: 2, reversed: true), -1, 0, "new direction after slop")
        print("ok: invalid values and mid-gesture settings changes cannot leak stale motion")

        converter.reset()
        _ = converter.update(contacts: pair())
        expect(converter.update(contacts: [Contact(id: 1, x: -100, y: -100),
                                            Contact(id: 2, x: 100, y: 100)]), 0, 0,
               "opposing finger movements do not move the centroid")
        precondition(!converter.isScrolling)
        print("touch scroll wheel: all passed")
    }
}
