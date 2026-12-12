/// Converts a two-finger touchscreen drag into relative mouse-wheel units.
/// Coordinates are UIKit points, with x increasing rightwards and y downwards.
/// No timer, velocity estimate, or release momentum is involved.
///
/// In the default direction, dragging down produces positive HID wheel (up),
/// and dragging right produces negative HID pan (left): the content follows the
/// fingers. The guest's Mouse natural-scrolling preference can invert the visible
/// result; `reversed` flips both output axes to accommodate that preference.
struct TouchScrollWheel {
    struct Contact {
        let id: Int
        let x: Double
        let y: Double
    }

    struct Delta: Equatable {
        let wheel: Int
        let pan: Int
        static let zero = Delta(wheel: 0, pan: 0)
    }

    private struct Pair: Equatable {
        let first: Int
        let second: Int
    }

    private struct Point {
        var x: Double = 0
        var y: Double = 0
    }

    /// A small initial movement is reserved for a two-finger tap. Once the
    /// centroid crosses this circle, further motion is proportional on each axis.
    private static let slop = 6.0
    private static let pointsPerUnit = 24.0
    private static let speedRange = 0.25...3.0

    private var pair: Pair?
    private var origin = Point()
    private var previous = Point()
    // Keep fractions in point units; rounding each callback would lose slow drags.
    private var wheelPoints = 0.0
    private var panPoints = 0.0
    private var lastSpeed = 1.0
    private var lastReversed = false

    /// True once gesture slop has been crossed, even before a whole wheel unit
    /// has accumulated. Callers can use this to suppress a subsequent tap.
    private(set) var isScrolling = false

    /// Call at cancellation, gesture end, or whenever the touchscreen route is
    /// disabled. The next valid pair starts a new gesture without prior fractions.
    mutating func reset() {
        pair = nil
        origin = Point()
        previous = Point()
        wheelPoints = 0
        panPoints = 0
        isScrolling = false
    }

    /// The first sample initializes the centroid and emits nothing. A changed
    /// contact identity, count, speed, or direction also starts afresh. Speed must
    /// be finite and in 0.25...3; invalid settings or coordinates reset the gesture.
    /// Output is displacement only: calling again at the same position emits zero.
    mutating func update(contacts: [Contact], speed: Double = 1, reversed: Bool = false) -> Delta {
        guard contacts.count == 2, contacts[0].id != contacts[1].id,
              speed.isFinite, Self.speedRange.contains(speed),
              contacts.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            reset()
            return .zero
        }
        let ids = Pair(first: min(contacts[0].id, contacts[1].id),
                       second: max(contacts[0].id, contacts[1].id))
        // Halve before adding so two large finite coordinates cannot overflow.
        let current = Point(x: contacts[0].x / 2 + contacts[1].x / 2,
                            y: contacts[0].y / 2 + contacts[1].y / 2)
        guard current.x.isFinite, current.y.isFinite else {
            reset()
            return .zero
        }
        if pair != ids || speed != lastSpeed || reversed != lastReversed {
            reset()
            pair = ids
            origin = current
            previous = current
            lastSpeed = speed
            lastReversed = reversed
            return .zero
        }

        var from = previous
        if !isScrolling {
            let x = current.x - origin.x, y = current.y - origin.y
            let radiusSquared = x * x + y * y
            guard radiusSquared.isFinite else {
                reset()
                return .zero
            }
            guard radiusSquared > Self.slop * Self.slop else {
                previous = current
                return .zero
            }

            // Find where this segment crossed the slop circle. Dropping the
            // whole first callback would make sensitivity depend on callback
            // subdivision. This fixed activation point retains its excess travel,
            // including when the path changes direction inside the slop circle.
            let dx = current.x - previous.x, dy = current.y - previous.y
            let px = previous.x - origin.x, py = previous.y - origin.y
            let a = dx * dx + dy * dy
            let b = 2 * (px * dx + py * dy)
            let c = px * px + py * py - Self.slop * Self.slop
            let discriminant = b * b - 4 * a * c
            guard a.isFinite, a > 0, discriminant.isFinite else {
                reset()
                return .zero
            }
            let fraction = min(1, max(0, (-b + max(0, discriminant).squareRoot()) / (2 * a)))
            from = Point(x: previous.x + fraction * dx, y: previous.y + fraction * dy)
            isScrolling = true
        }

        let direction = reversed ? -1.0 : 1.0
        let vertical = wheelPoints + (current.y - from.y) * speed * direction
        let horizontal = panPoints - (current.x - from.x) * speed * direction
        guard let wheel = Self.extract(vertical), let pan = Self.extract(horizontal) else {
            reset()
            return .zero
        }
        wheelPoints = wheel.remainder
        panPoints = pan.remainder
        previous = current
        return Delta(wheel: wheel.units, pan: pan.units)
    }

    private static func extract(_ points: Double) -> (units: Int, remainder: Double)? {
        guard points.isFinite else { return nil }
        var value = points / pointsPerUnit
        // Coordinate subtraction and non-integral speeds can land just below an
        // exact detent. Correct only floating-point noise, not visible subpixels.
        let nearest = value.rounded()
        if abs(value - nearest) < 1e-12 { value = nearest }
        let whole = value.rounded(.towardZero)
        guard let units = Int(exactly: whole),
              units >= Int(Int32.min), units <= Int(Int32.max) else { return nil }
        var remainder = points - Double(units) * pointsPerUnit
        if abs(remainder) < 1e-10 { remainder = 0 }
        return (units, remainder)
    }
}
