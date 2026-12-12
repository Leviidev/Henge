/// Routes one touchscreen gesture to exactly one guest input device at a time.
/// Independent of UIKit so contact transitions can be tested without an iPad.
struct TouchScrollRouting {
    enum Mode: String { case wheel, trackpad }

    static let modeKey = "henge.touchscreen.scrollMode"
    static let speedKey = "henge.touchscreen.wheelSpeed"
    static let reverseKey = "henge.touchscreen.reverseWheel"

    struct Plan {
        let release: [Int32]
        let begin: [Int32]
        let move: [Int32]
        let wheel: Bool
        let resetWheel: Bool
        let cancelled: Bool
    }

    private(set) var mode: Mode?
    private var nativeIDs: Set<Int32> = []
    private var wheelPair: Set<Int32> = []
    private var enteredWheel = false
    private var nativeLatched = false
    private var cancelledUntilLift = false
    var isWheelActive: Bool { !wheelPair.isEmpty }

    /// `ids` is the complete set of contacts still down, after adding/removing
    /// touches for this event. Apply releases before begins/moves or wheel input.
    /// A preference change takes effect only after every finger has lifted.
    mutating func update(ids: Set<Int32>, requestedMode: Mode, usbReady: Bool,
                         cancelled: Bool = false) -> Plan {
        if mode == nil && !ids.isEmpty {
            // Do not start a wheel gesture before the guest has a mouse driver.
            // Choose the fallback once, rather than changing devices mid-gesture.
            mode = requestedMode == .wheel && !usbReady ? .trackpad : requestedMode
        }
        if cancelled { cancelledUntilLift = true }
        if mode == .wheel && enteredWheel && !nativeLatched && !usbReady {
            // Never replay an interrupted wheel gesture through the trackpad.
            cancelledUntilLift = true
        }

        var targetIDs: Set<Int32> = []
        var useWheel = false
        if !cancelledUntilLift {
            if mode == .trackpad || nativeLatched {
                targetIDs = ids
            } else if ids.count >= 3 {
                // Keep three/four-finger Mac gestures native until all lift,
                // including the two-finger tail as fingers leave one at a time.
                nativeLatched = true
                targetIDs = ids
            } else if ids.count == 2 {
                enteredWheel = true
                if usbReady { useWheel = true }
                else { cancelledUntilLift = true }
            } else if ids.count == 1 && !enteredWheel {
                targetIDs = ids
            }
            // After two-finger wheel input, a leftover finger must not suddenly
            // move the pointer. A new pair can start with a fresh wheel baseline.
        }

        let nextPair = useWheel ? ids : []
        let plan = Plan(release: nativeIDs.subtracting(targetIDs).sorted(),
                        begin: targetIDs.subtracting(nativeIDs).sorted(),
                        move: targetIDs.intersection(nativeIDs).sorted(),
                        wheel: useWheel, resetWheel: nextPair != wheelPair,
                        cancelled: cancelledUntilLift)
        nativeIDs = targetIDs
        wheelPair = nextPair
        if ids.isEmpty { self = TouchScrollRouting() }
        return plan
    }
}
