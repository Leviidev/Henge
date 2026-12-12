// Pure Swift; this test uses the production routing model without UIKit.
// On a Mac:
// xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library ios/Henge/TouchScrollRouting.swift tests/test_touch_scroll_routing.swift -o /tmp/henge-touch-routing-test
// /tmp/henge-touch-routing-test

@main
struct TouchScrollRoutingTests {
    typealias Mode = TouchScrollRouting.Mode

    static func require(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }

    /// Record the guest's held contacts while applying each real routing plan.
    /// Releases are applied first, as required by the UIKit integration. Every
    /// wheel plan must leave this guest model with no native contacts held.
    struct Harness {
        var routing = TouchScrollRouting()
        var native: Set<Int32> = []

        mutating func event(_ name: String, _ ids: [Int32], requested: TouchScrollRouting.Mode = .wheel,
                            ready: Bool = true, cancelInput: Bool = false,
                            release: [Int32] = [], begin: [Int32] = [], move: [Int32] = [],
                            wheel: Bool = false, reset: Bool = false, cancelled: Bool = false) {
            let contacts = Set(ids)
            TouchScrollRoutingTests.require(contacts.count == ids.count, "\(name): invalid test input has duplicate IDs")
            let plan = routing.update(ids: contacts, requestedMode: requested,
                                      usbReady: ready, cancelled: cancelInput)
            TouchScrollRoutingTests.require(plan.release == release, "\(name): release \(plan.release), expected \(release)")
            TouchScrollRoutingTests.require(plan.begin == begin, "\(name): begin \(plan.begin), expected \(begin)")
            TouchScrollRoutingTests.require(plan.move == move, "\(name): move \(plan.move), expected \(move)")
            TouchScrollRoutingTests.require(plan.wheel == wheel, "\(name): unexpected wheel route")
            TouchScrollRoutingTests.require(plan.resetWheel == reset, "\(name): unexpected wheel-baseline reset")
            TouchScrollRoutingTests.require(plan.cancelled == cancelled, "\(name): unexpected cancellation state")

            for id in plan.release {
                TouchScrollRoutingTests.require(native.remove(id) == id, "\(name): released an unowned contact \(id)")
            }
            for id in plan.begin {
                TouchScrollRoutingTests.require(native.insert(id).inserted, "\(name): began a contact twice: \(id)")
            }
            TouchScrollRoutingTests.require(Set(plan.move).isSubset(of: native), "\(name): moved an unowned contact")
            TouchScrollRoutingTests.require(native == Set(plan.begin + plan.move), "\(name): native contact was left behind")
            TouchScrollRoutingTests.require(native.isSubset(of: contacts), "\(name): native contact survived its physical lift")
            TouchScrollRoutingTests.require(routing.isWheelActive == plan.wheel, "\(name): active wheel state disagrees with plan")
            if plan.wheel {
                TouchScrollRoutingTests.require(contacts.count == 2, "\(name): wheel requires exactly two contacts")
                TouchScrollRoutingTests.require(native.isEmpty && plan.begin.isEmpty && plan.move.isEmpty,
                        "\(name): native contacts and wheel would be delivered together")
            }
            if plan.cancelled {
                TouchScrollRoutingTests.require(native.isEmpty && !plan.wheel, "\(name): cancelled input still reaches guest")
            }
            if contacts.isEmpty {
                TouchScrollRoutingTests.require(native.isEmpty && routing.mode == nil && !routing.isWheelActive,
                        "\(name): all-up did not reset the whole gesture")
            }
        }
    }

    static func testWheelHandoffAndLeftoverFinger() {
        var h = Harness()
        h.event("first finger points", [1], begin: [1])
        h.event("one-finger movement stays native", [1], move: [1])
        h.event("second finger releases native before wheel", [1, 2], release: [1], wheel: true, reset: true)
        h.event("same pair keeps wheel baseline", [2, 1], wheel: true)
        h.event("one finger left cannot move pointer", [2], reset: true)
        h.event("leftover movement remains suppressed", [2])
        h.event("last finger lifts", [])
        h.event("next gesture can point", [2], begin: [2])
        h.event("next gesture releases pointer", [], release: [2])
    }

    static func testReplacementPairResets() {
        var h = Harness()
        h.event("pair starts wheel", [1, 2], wheel: true, reset: true)
        h.event("replacement at unchanged count resets", [2, 3], wheel: true, reset: true)
        h.event("array order alone does not reset", [3, 2], wheel: true)
        h.event("both contacts replaced resets", [4, 5], wheel: true, reset: true)
        h.event("temporary lone contact clears baseline", [5], reset: true)
        h.event("new pair after partial lift reanchors", [1, 5], wheel: true, reset: true)
        h.event("all-up clears last pair", [], reset: true)
    }

    static func testThreeFingerNativeLatch() {
        var h = Harness()
        h.event("two fingers use wheel", [1, 2], wheel: true, reset: true)
        h.event("third finger switches to fresh native contacts", [1, 2, 3], begin: [1, 2, 3], reset: true)
        h.event("native gesture ignores USB loss", [1, 2, 3], ready: false, move: [1, 2, 3])
        h.event("three-to-two stays native", [1, 3], release: [2], move: [1, 3])
        h.event("native tail stays native with one finger", [3], release: [1], move: [3])
        h.event("native latch ends only at all-up", [], release: [3])
        h.event("next pair may use wheel again", [1, 2], wheel: true, reset: true)
        h.event("next pair ends", [], reset: true)
    }

    static func testFourFingerRoutes() {
        var h = Harness()
        h.event("one finger starts", [1], begin: [1])
        h.event("two fingers enter wheel", [1, 2], release: [1], wheel: true, reset: true)
        h.event("four fingers enter native together", [1, 2, 3, 4], begin: [1, 2, 3, 4], reset: true)
        h.event("four-finger movement is native", [4, 3, 2, 1], move: [1, 2, 3, 4])
        h.event("four-to-three stays native", [2, 3, 4], release: [1], move: [2, 3, 4])
        h.event("four-to-two tail cannot restart wheel", [3, 4], release: [2], move: [3, 4])
        h.event("four-finger gesture ends", [], release: [3, 4])
        h.event("initial four-contact event is native", [1, 2, 3, 4], begin: [1, 2, 3, 4])
        h.event("four-contact tap releases every native contact", [], release: [1, 2, 3, 4])
    }

    static func testPreferencesApplyNextGesture() {
        var h = Harness()
        h.event("wheel preference captured with first finger", [1], begin: [1])
        h.event("mid-gesture native preference is deferred", [1, 2], requested: .trackpad,
                release: [1], wheel: true, reset: true)
        require(h.routing.mode == .wheel, "wheel preference changed during gesture")
        h.event("wheel remains selected", [1, 2], requested: .trackpad, wheel: true)
        h.event("wheel gesture ends", [], requested: .trackpad, reset: true)
        h.event("next gesture uses requested native preference", [1, 2], requested: .trackpad, begin: [1, 2])
        h.event("mid-gesture wheel preference is deferred", [1, 2], requested: .wheel, move: [1, 2])
        require(h.routing.mode == .trackpad, "native preference changed during gesture")
        h.event("native gesture ends", [], release: [1, 2])
        h.event("following gesture applies wheel preference", [1, 2], wheel: true, reset: true)
        h.event("following gesture ends", [], reset: true)
    }

    static func testInitialUSBReadinessFallback() {
        var h = Harness()
        h.event("unready USB chooses native at gesture start", [1], ready: false, begin: [1])
        require(h.routing.mode == .trackpad, "initially unavailable USB did not select native fallback")
        h.event("USB becoming ready cannot change fallback", [1, 2], begin: [2], move: [1])
        h.event("fallback remains native through later USB loss", [1, 2], ready: false, move: [1, 2])
        h.event("fallback releases at all-up", [], release: [1, 2])
        h.event("next ready gesture uses wheel", [1, 2], wheel: true, reset: true)
        h.event("ready gesture ends", [], reset: true)
        h.event("simultaneous unready pair also falls back", [2, 4], ready: false, begin: [2, 4])
        h.event("unready pair fallback ends", [], ready: false, release: [2, 4])
    }

    static func testUSBDisappearanceCancelsUntilLift() {
        var h = Harness()
        h.event("wheel starts while USB ready", [1, 2], wheel: true, reset: true)
        h.event("USB loss cancels wheel", [1, 2], ready: false, reset: true, cancelled: true)
        h.event("USB recovery cannot resume same gesture", [1, 2], cancelled: true)
        h.event("adding a third finger cannot replay cancelled gesture", [1, 2, 3], cancelled: true)
        h.event("cancelled two-finger tail remains silent", [2, 3], cancelled: true)
        h.event("cancelled single finger remains silent", [3], cancelled: true)
        h.event("cancellation is visible on final all-up plan", [], cancelled: true)
        h.event("fresh gesture works after recovery", [1, 2], wheel: true, reset: true)
        h.event("fresh gesture ends", [], reset: true)

        h.event("native first finger before USB loss", [1], begin: [1])
        h.event("loss just before entering wheel releases first finger", [1, 2], ready: false,
                release: [1], cancelled: true)
        h.event("recovery after failed entry stays silent", [1, 2], cancelled: true)
        h.event("failed-entry gesture ends", [], cancelled: true)
    }

    static func testPartialCancellation() {
        var h = Harness()
        h.event("native pair before partial cancel", [1, 2], requested: .trackpad, begin: [1, 2])
        h.event("partial cancellation releases even retained native finger", [2], requested: .trackpad,
                cancelInput: true, release: [1, 2], cancelled: true)
        h.event("remaining cancelled finger cannot resume", [2], requested: .trackpad, cancelled: true)
        h.event("new finger does not undo cancellation", [2, 3], cancelled: true)
        h.event("partial native cancellation finishes", [], cancelled: true)

        h.event("wheel pair before partial cancel", [1, 2], wheel: true, reset: true)
        h.event("partial cancellation discards wheel baseline", [2], cancelInput: true, reset: true, cancelled: true)
        h.event("new pair cannot resume cancelled wheel", [2, 3], cancelled: true)
        h.event("partial wheel cancellation finishes", [], cancelled: true)
        h.event("gesture after cancellation takes new preference", [1, 2], requested: .trackpad, begin: [1, 2])
        h.event("new preference gesture ends", [], release: [1, 2])
    }

    static func testLifecycleAndLateReadinessCancellation() {
        var h = Harness()
        h.event("native contacts before view leaves window", [1, 2, 3], begin: [1, 2, 3])
        h.event("whole-view cancellation releases all contacts", [], cancelInput: true,
                release: [1, 2, 3], cancelled: true)
        h.event("duplicate all-up cleanup is harmless", [])
        h.event("wheel contacts after returning", [1, 2], wheel: true, reset: true)
        // sendWheelInput's second readiness check can fail after a wheel plan.
        // The integration feeds that failure back as explicit cancellation.
        h.event("late readiness guard explicitly cancels", [1, 2], cancelInput: true, reset: true, cancelled: true)
        h.event("next ready callback cannot restart late-cancelled gesture", [1, 2], cancelled: true)
        h.event("late-cancelled gesture clears at all-up", [], cancelled: true)
        h.event("new wheel gesture is independent", [1, 2], wheel: true, reset: true)
        h.event("whole-view cancellation also resets wheel", [], cancelInput: true, reset: true, cancelled: true)
        h.event("idle cancellation leaves no latched state", [], cancelInput: true, cancelled: true)
        h.event("fresh native point after repeated cleanup", [1], begin: [1])
        h.event("final all-up", [], release: [1])
    }

    static func main() {
        testWheelHandoffAndLeftoverFinger()
        testReplacementPairResets()
        testThreeFingerNativeLatch()
        testFourFingerRoutes()
        testPreferencesApplyNextGesture()
        testInitialUSBReadinessFallback()
        testUSBDisappearanceCancelsUntilLift()
        testPartialCancellation()
        testLifecycleAndLateReadinessCancellation()
        print("PASS: touchscreen routing transitions, exclusive delivery, readiness, cancellation, and gesture reset")
    }
}
