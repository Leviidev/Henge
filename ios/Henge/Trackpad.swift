import SwiftUI
import UIKit

/// One finger points through the virtual Magic Trackpad 2. By default, two fingers
/// scroll through the ordinary USB mouse instead; three fingers keep native Mac
/// gestures and four reveal the session controls. Settings can restore the native
/// trackpad path for all fingers. Only one scrolling path is active at a time.
///
/// Clicking depends on the input mode (Settings > Trackpad):
///  - Touchscreen: the surface itself clicks. A quick tap is a left click, a quick
///    two-finger tap is a right click, and touching then holding presses the button
///    down so moving drags. These go out as mouse buttons alongside the pad's fingers.
///  - Volume buttons: the surface only points and gestures; the clicks live on the
///    volume keys (VolumeClicks), so a tap here does nothing.
/// Only fingers count: a real trackpad or mouse goes through HardwareMouse.
struct Trackpad: UIViewRepresentable {
    /// Four fingers tapped together: the session shows its hidden controls.
    static let revealTap = Notification.Name("henge.trackpad.revealTap")

    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {}

    final class Surface: UIView, UIPointerInteractionDelegate {
        /// The emulated pad's sensor, in the Magic Trackpad 2's own units.
        private static let sensorW: Int32 = 8134
        private static let sensorH: Int32 = 5206
        private static let holdTime: TimeInterval = 0.4
        private static let tapTime: TimeInterval = 0.3
        private static let tapDistance: CGFloat = 8

        private struct Finger { var touch: UITouch; var id: Int32 }

        private var fingers: [Finger] = []
        private var freeIds = Set<Int32>(1...5) /* a touch screen reports five fingers at most */
        private var started = Date()
        private var travelled: CGFloat = 0
        private var mostFingers = 0
        private var touchesLogged = 0
        private var gestureCancelled = false
        private var routing = TouchScrollRouting()
        private var wheel = TouchScrollWheel()
        private var gestureScrollMode = TouchScrollRouting.Mode.wheel
        private var gestureWheelSpeed = 1.0
        private var gestureWheelReversed = false
        private var wheelUsed = false
        private var wheelMoved = false
        private var wheelUpdates = 0
        private var wheelTotal = 0
        private var panTotal = 0

        /* Touchscreen-mode clicking. */
        private var holding = false
        private var holdTimer: Timer?
        private let buzz = UIImpactFeedbackGenerator(style: .medium)
        private var tapsClick: Bool { VolumeClicks.inputMode == .touchscreen }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
            addInteraction(UIPointerInteraction(delegate: self))
            NotificationCenter.default.addObserver(self, selector: #selector(cancelTouchInput),
                name: UIApplication.willResignActiveNotification, object: nil)
        }

        deinit {
            holdTimer?.invalidate()
            NotificationCenter.default.removeObserver(self)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { cancelTouchInput() }
        }

        /// Over the Mac there is only the Mac's pointer, if iPadOS hasn't locked its own away.
        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

        required init?(coder: NSCoder) { fatalError("made in code") }

        /// Where the finger is on the pad's sensor, in its units.
        private func sensor(_ t: UITouch) -> (Int32, Int32) {
            let p = t.location(in: self)
            // One scale for both axes. The view and the pad's sensor are different
            // shapes, so stretching the view to fill the sensor would make a finger
            // move the pointer further on one axis than the other. Map the view to a
            // centred part of the sensor at a single scale instead.
            let w = max(Double(bounds.width), 1), h = max(Double(bounds.height), 1)
            let scale = min(Double(Self.sensorW) / w, Double(Self.sensorH) / h)
            let x = (Double(p.x) - w / 2) * scale + Double(Self.sensorW) / 2
            let y = (Double(p.y) - h / 2) * scale + Double(Self.sensorH) / 2
            return (Int32(min(max(x, 0), Double(Self.sensorW))),
                    Int32(min(max(y, 0), Double(Self.sensorH))))
        }

        /* A touch sample's own clock, in ms. The guest derives finger speed from the
           timestamp deltas, so reports must carry the sample time, not the moment we
           process the event -- otherwise a burst of samples reads as one enormous flick
           and scroll inertia goes wild on release. */
        private static func ms(_ t: TimeInterval) -> UInt32 { UInt32(truncatingIfNeeded: Int(t * 1000)) }

        private func startTouchGesture() {
            started = Date()
            travelled = 0
            mostFingers = 0
            gestureCancelled = false
            wheelUsed = false
            wheelMoved = false
            wheelUpdates = 0
            wheelTotal = 0
            panTotal = 0
            wheel.reset()
            let defaults = UserDefaults.standard
            gestureScrollMode = TouchScrollRouting.Mode(rawValue:
                defaults.string(forKey: TouchScrollRouting.modeKey) ?? "") ?? .wheel
            let speed = defaults.object(forKey: TouchScrollRouting.speedKey) == nil
                ? 1.0 : defaults.double(forKey: TouchScrollRouting.speedKey)
            gestureWheelSpeed = speed.isFinite ? min(max(speed, 0.25), 3.0) : 1.0
            gestureWheelReversed = defaults.bool(forKey: TouchScrollRouting.reverseKey)
            if tapsClick { buzz.prepare() }
        }

        /// Apply contact releases before starting a different input device.
        /// Wheel scrolling never enters the native trackpad report queue or
        /// its guest gesture recognizer.
        private func routeTouches(timestamp: TimeInterval, cancelled: Bool = false) {
            let starting = routing.mode == nil && !fingers.isEmpty
            let plan = routing.update(ids: Set(fingers.map(\.id)),
                requestedMode: gestureScrollMode, usbReady: henge_vm_usb_mouse_ready() != 0,
                cancelled: cancelled)
            gestureCancelled = gestureCancelled || plan.cancelled
            if starting && gestureScrollMode == .wheel && routing.mode == .trackpad {
                HengeLog.log("input", "touchscreen uses trackpad for this gesture: USB mouse is not ready")
            }
            if plan.resetWheel { wheel.reset() }
            let ts = Self.ms(timestamp)
            for id in plan.release { henge_vm_touch(id, 2, 0, 0, ts) }
            for id in plan.begin {
                guard let finger = fingers.first(where: { $0.id == id }) else { continue }
                let (x, y) = sensor(finger.touch)
                henge_vm_touch(id, 0, x, y, ts)
            }
            for id in plan.move {
                guard let finger = fingers.first(where: { $0.id == id }) else { continue }
                let (x, y) = sensor(finger.touch)
                henge_vm_touch(id, 1, x, y, ts)
            }
            if !plan.move.isEmpty { henge_vm_touch_frame(ts) }
            if plan.wheel { sendWheelInput() }
        }

        private func sendWheelInput() {
            guard henge_vm_usb_mouse_ready() != 0 else {
                wheel.reset()
                // Readiness can disappear after the routing check. Latch the
                // cancellation rather than reanchoring and resuming on recovery.
                routeTouches(timestamp: fingers.map { $0.touch.timestamp }.max() ?? 0,
                             cancelled: true)
                return
            }
            if !wheelUsed {
                wheelUsed = true
                HengeLog.log("input", "touch wheel started: speed=\(gestureWheelSpeed), reverse=\(gestureWheelReversed)")
            }
            let contacts = fingers.map { finger -> TouchScrollWheel.Contact in
                let p = finger.touch.location(in: self)
                return .init(id: Int(finger.id), x: Double(p.x), y: Double(p.y))
            }
            let delta = wheel.update(contacts: contacts, speed: gestureWheelSpeed,
                                     reversed: gestureWheelReversed)
            wheelMoved = wheelMoved || wheel.isScrolling
            wheelUpdates += 1
            guard delta.wheel != 0 || delta.pan != 0 else { return }
            let vertical = Int32(clamping: delta.wheel), horizontal = Int32(clamping: delta.pan)
            wheelTotal += Int(vertical)
            panTotal += Int(horizontal)
            henge_vm_usb_mouse_scroll(vertical, horizontal)
        }

        private func logWheelEnd() {
            if wheelUsed {
                HengeLog.log("input", "touch wheel ended: updates=\(wheelUpdates), wheel=\(wheelTotal), pan=\(panTotal), cancelled=\(gestureCancelled)")
            }
        }

        @objc private func cancelTouchInput() {
            guard !fingers.isEmpty else { wheel.reset(); cancelHold(); return }
            gestureCancelled = true
            cancelHold()
            if holding { holding = false; henge_vm_mouse_button(0, 0) }
            let ts = fingers.map { $0.touch.timestamp }.max() ?? 0
            fingers.removeAll()
            freeIds = Set<Int32>(1...5)
            routeTouches(timestamp: ts, cancelled: true)
            wheel.reset()
            logWheelEnd()
            StickyKeys.shared.releaseAll()
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let touches = touches.filter { $0.type != .indirectPointer }
            guard !touches.isEmpty else { return }
            if fingers.isEmpty { startTouchGesture() }
            for t in touches {
                guard let id = freeIds.min() else { break }
                freeIds.remove(id)
                fingers.append(Finger(touch: t, id: id))
                let (x, y) = sensor(t)
                if touchesLogged < 12 {
                    touchesLogged += 1
                    HengeLog.log("input", "touchscreen: finger \(id) down at \(x),\(y)")
                }
            }
            mostFingers = max(mostFingers, fingers.count)
            if fingers.count >= 2 {
                cancelHold()
                if holding { /* a drag becomes a multi-finger gesture */
                    holding = false
                    henge_vm_mouse_button(0, 0)
                }
            } else if tapsClick && !gestureCancelled && !wheelUsed {
                armHold()
            }
            routeTouches(timestamp: fingers.map { $0.touch.timestamp }.max() ?? 0)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            var moved = false
            for t in touches where t.type != .indirectPointer {
                guard fingers.contains(where: { $0.touch == t }) else { continue }
                let now = t.location(in: self), before = t.previousLocation(in: self)
                travelled += abs(now.x - before.x) + abs(now.y - before.y)
                moved = true
            }
            /* Moving means pointing or a gesture, not a tap or a press-to-drag. */
            if tapsClick && travelled >= Self.tapDistance && !holding { cancelHold() }
            if moved {
                routeTouches(timestamp: fingers.map { $0.touch.timestamp }.max() ?? 0)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: false) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { lift(touches, cancelled: true) }

        private func lift(_ touches: Set<UITouch>, cancelled: Bool) {
            guard fingers.contains(where: { touches.contains($0.touch) }) else { return }
            if cancelled {
                gestureCancelled = true
                cancelHold()
                if holding { holding = false; henge_vm_mouse_button(0, 0) }
            } else if routing.isWheelActive {
                // Include the last delivered positions, then stop immediately.
                // There is no host momentum timer or deferred wheel replay.
                sendWheelInput()
            }
            fingers.removeAll { finger in
                guard touches.contains(finger.touch), finger.touch.type != .indirectPointer else { return false }
                freeIds.insert(finger.id)
                return true
            }
            let ts = touches.map(\.timestamp).max() ?? 0
            routeTouches(timestamp: ts, cancelled: cancelled)
            guard fingers.isEmpty else { return } /* fingers still down: the gesture goes on */
            /* The whole gesture is over. */
            cancelHold()
            let wasHolding = holding
            if holding {
                holding = false
                henge_vm_mouse_button(0, 0) /* release even if the click mode changed */
            }
            if tapsClick && !wasHolding {
                let quick = Date().timeIntervalSince(started) < Self.tapTime
                let still = travelled < Self.tapDistance
                if quick && still && !gestureCancelled && !wheelMoved {
                    if mostFingers == 1 { click(0) }      /* a tap is a left click */
                    else if mostFingers == 2 { click(1) } /* a two-finger tap is a right click */
                }
            }
            if !gestureCancelled, mostFingers >= 4, travelled < Self.tapDistance * 3, Date().timeIntervalSince(started) < Self.tapTime * 2 {
                NotificationCenter.default.post(name: Trackpad.revealTap, object: nil)
            }
            wheel.reset()
            logWheelEnd()
            StickyKeys.shared.releaseAll()
        }

        /// A brief press of a mouse button: down then up.
        private func click(_ button: Int32) {
            // A real secondary button is independent of the guest's modifier
            // remapping. Keep the legacy fallback until its USB mouse is ready.
            if button != 1 || henge_vm_usb_mouse_click(button) == 0 {
                henge_vm_mouse_button(button, 1)
                henge_vm_mouse_button(button, 0)
            }
            buzz.impactOccurred()
        }

        /// A finger that stays put presses the left button down, so moving it drags.
        private func armHold() {
            cancelHold()
            let timer = Timer(timeInterval: Self.holdTime, repeats: false) { [weak self] _ in
                guard let self, self.fingers.count == 1, self.travelled < Self.tapDistance,
                      self.tapsClick, !self.gestureCancelled, !self.wheelUsed else { return }
                self.holding = true
                henge_vm_mouse_button(0, 1)
                self.buzz.impactOccurred()
            }
            RunLoop.main.add(timer, forMode: .common)
            holdTimer = timer
        }

        private func cancelHold() {
            holdTimer?.invalidate()
            holdTimer = nil
        }
    }
}

/// One mouse button you can hold: down when touched, up when let go.
struct MouseButton: View {
    let title: String
    let button: Int32
    @State private var down = false

    var body: some View {
        Text(title)
            .font(.system(size: 15))
            .foregroundStyle(down ? Desk.text : Desk.dim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(down ? Desk.raised : Color.clear)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !down else { return }
                        down = true
                        henge_vm_mouse_button(button, 1)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    .onEnded { _ in
                        down = false
                        henge_vm_mouse_button(button, 0)
                        StickyKeys.shared.releaseAll()
                    }
            )
            .accessibilityLabel(title)
    }
}
