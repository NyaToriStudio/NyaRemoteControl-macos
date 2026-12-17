import CoreHaptics
import Foundation
import GameController
import NyaMacCore

/// Maps USB / Bluetooth macOS `GCController` state to `nya.v1.Gamepad` (XInput layout)
/// and drives `CoreHaptics` rumble feedback from host `GamepadRumble` messages.
/// Shared across sessions so `GCController.valueChangedHandler` always routes to the focused session.
final class GamepadManager {
    private let sessionLock = NSLock()
    private weak var targetSession: NyaSessionClient?
    private var started: Bool = false
    private var observers: [NSObjectProtocol] = []
    private var leftHapticEngine: CHHapticEngine?
    private var rightHapticEngine: CHHapticEngine?
    private var leftPlayer: CHHapticAdvancedPatternPlayer?
    private var rightPlayer: CHHapticAdvancedPatternPlayer?

    init(session: NyaSessionClient? = nil) {
        self.targetSession = session
    }

    func setTargetSession(_ session: NyaSessionClient?) {
        sessionLock.lock()
        let prev = targetSession
        targetSession = session
        sessionLock.unlock()
        if prev !== session {
            stopHaptics()
        }
    }

    private func currentSession() -> NyaSessionClient? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return targetSession
    }

    func start() {
        guard !started else { return }
        started = true
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.attach(c) }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.stopHaptics()
            self?.currentSession()?.sendGamepad(index: 0, connected: false, buttons: 0, leftTrigger: 0, rightTrigger: 0, lx: 0, ly: 0, rx: 0, ry: 0)
        })
        for c in GCController.controllers() {
            attach(c)
        }
    }

    func stop() {
        guard started else { return }
        started = false
        stopHaptics()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
    }

    func rumble(for session: NyaSessionClient, index: UInt32, largeMotor: UInt32, smallMotor: UInt32) {
        guard currentSession() === session else { return }
        rumble(index: index, largeMotor: largeMotor, smallMotor: smallMotor)
    }

    func rumble(index: UInt32, largeMotor: UInt32, smallMotor: UInt32) {
        guard index == 0 else { return }
        let largeIntensity = min(1.0, max(0.0, Float(largeMotor) / 255.0))
        let smallIntensity = min(1.0, max(0.0, Float(smallMotor) / 255.0))
        DispatchQueue.main.async {
            self.applyRumble(engine: self.leftHapticEngine, player: &self.leftPlayer, intensity: largeIntensity, sharpness: 0.25)
            self.applyRumble(engine: self.rightHapticEngine, player: &self.rightPlayer, intensity: smallIntensity, sharpness: 0.85)
        }
    }

    private func attach(_ controller: GCController) {
        guard let gp = controller.extendedGamepad else { return }
        setupHaptics(for: controller)
        gp.valueChangedHandler = { [weak self] pad, _ in
            guard let self else { return }
            var buttons: UInt32 = 0
            if pad.dpad.up.isPressed { buttons |= 0x0001 }
            if pad.dpad.down.isPressed { buttons |= 0x0002 }
            if pad.dpad.left.isPressed { buttons |= 0x0004 }
            if pad.dpad.right.isPressed { buttons |= 0x0008 }
            if pad.buttonMenu.isPressed { buttons |= 0x0010 }
            if pad.buttonOptions?.isPressed == true { buttons |= 0x0020 }
            if pad.leftThumbstickButton?.isPressed == true { buttons |= 0x0040 }
            if pad.rightThumbstickButton?.isPressed == true { buttons |= 0x0080 }
            if pad.leftShoulder.isPressed { buttons |= 0x0100 }
            if pad.rightShoulder.isPressed { buttons |= 0x0200 }
            if pad.buttonA.isPressed { buttons |= 0x1000 }
            if pad.buttonB.isPressed { buttons |= 0x2000 }
            if pad.buttonX.isPressed { buttons |= 0x4000 }
            if pad.buttonY.isPressed { buttons |= 0x8000 }

            self.currentSession()?.sendGamepad(
                index: 0,
                connected: true,
                buttons: buttons,
                leftTrigger: UInt32(pad.leftTrigger.value * 255.0),
                rightTrigger: UInt32(pad.rightTrigger.value * 255.0),
                lx: Int32(pad.leftThumbstick.xAxis.value * 32767.0),
                ly: Int32(pad.leftThumbstick.yAxis.value * 32767.0),
                rx: Int32(pad.rightThumbstick.xAxis.value * 32767.0),
                ry: Int32(pad.rightThumbstick.yAxis.value * 32767.0)
            )
        }
    }

    private func setupHaptics(for controller: GCController) {
        stopHaptics()
        guard let haptics = controller.haptics else { return }
        if let left = haptics.createEngine(withLocality: .leftHandle) ?? haptics.createEngine(withLocality: .default) {
            try? left.start()
            self.leftHapticEngine = left
        }
        if let right = haptics.createEngine(withLocality: .rightHandle) {
            try? right.start()
            self.rightHapticEngine = right
        }
    }

    private func applyRumble(
        engine: CHHapticEngine?,
        player: inout CHHapticAdvancedPatternPlayer?,
        intensity: Float,
        sharpness: Float
    ) {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
        guard let engine, intensity > 0.01 else { return }
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: 0,
            duration: 1.5
        )
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []),
              let p = try? engine.makeAdvancedPlayer(with: pattern) else { return }
        try? engine.start()
        try? p.start(atTime: CHHapticTimeImmediate)
        player = p
    }

    private func stopHaptics() {
        try? leftPlayer?.stop(atTime: CHHapticTimeImmediate)
        try? rightPlayer?.stop(atTime: CHHapticTimeImmediate)
        leftPlayer = nil
        rightPlayer = nil
        leftHapticEngine?.stop(completionHandler: nil)
        rightHapticEngine?.stop(completionHandler: nil)
        leftHapticEngine = nil
        rightHapticEngine = nil
    }
}
