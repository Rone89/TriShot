import Foundation
import CoreMotion
import UIKit
import QuartzCore

/// Lightweight CoreMotion horizon level helper (~30Hz + low-pass filter + hysteresis haptic snap).
/// Active strictly while the camera viewfinder is in foreground and `horizonLevelEnabled == true`.
@MainActor
final class HorizonLevelService: ObservableObject {
    @Published private(set) var rollDegrees: Double = 0.0
    @Published private(set) var isLeveled: Bool = false
    @Published private(set) var isVisible: Bool = false

    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.trishot.motion.horizon"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private let levelHaptic = UIImpactFeedbackGenerator(style: .soft)
    private var isRunning = false
    private var filteredDegrees: Double = 0.0
    private var hasInitialSample = false
    private var lastHapticTime: CFTimeInterval = 0

    // Enter leveled within 1.2°, exit only past 2.2° to prevent buzzing jitter
    private let enterThresholdDegrees: Double = 1.2
    private let exitThresholdDegrees: Double = 2.2
    private let hapticCooldownSeconds: CFTimeInterval = 0.65

    func setActive(_ active: Bool) {
        if active {
            startIfNeeded()
        } else {
            stop()
        }
    }

    private func startIfNeeded() {
        guard !isRunning else { return }
        guard motionManager.isDeviceMotionAvailable else {
            isVisible = false
            return
        }

        isRunning = true
        hasInitialSample = false
        levelHaptic.prepare()
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0

        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let motion else { return }
            let g = motion.gravity

            // Hide indicator when phone is pointing nearly straight up or down (flat-lay / overhead)
            let isNearlyFlat = abs(g.z) > 0.86
            // Portrait roll relative to horizon: 0° = perfectly upright portrait
            let rawRad = atan2(g.x, -g.y)
            var rawDeg = rawRad * 180.0 / .pi
            // Clamp visual tilt smoothly to [-45°, +45°]
            rawDeg = max(-45.0, min(45.0, rawDeg))

            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                self.processSample(rawDegrees: rawDeg, isNearlyFlat: isNearlyFlat)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        motionManager.stopDeviceMotionUpdates()
        isVisible = false
        isLeveled = false
        rollDegrees = 0.0
        hasInitialSample = false
    }

    private func processSample(rawDegrees: Double, isNearlyFlat: Bool) {
        if isNearlyFlat {
            if isVisible {
                isVisible = false
                isLeveled = false
            }
            return
        }

        if !hasInitialSample {
            filteredDegrees = rawDegrees
            hasInitialSample = true
        } else {
            let alpha = 0.22
            filteredDegrees += (rawDegrees - filteredDegrees) * alpha
        }

        let absDeg = abs(filteredDegrees)
        let wasLeveled = isLeveled

        let nextLeveled: Bool
        if wasLeveled {
            nextLeveled = absDeg <= exitThresholdDegrees
        } else {
            nextLeveled = absDeg <= enterThresholdDegrees
        }

        isVisible = true
        rollDegrees = nextLeveled ? 0.0 : filteredDegrees
        isLeveled = nextLeveled

        if !wasLeveled && nextLeveled {
            let now = CACurrentMediaTime()
            if now - lastHapticTime >= hapticCooldownSeconds {
                lastHapticTime = now
                levelHaptic.impactOccurred(intensity: 0.65)
                levelHaptic.prepare()
            }
        }
    }

    deinit {
        motionManager.stopDeviceMotionUpdates()
    }
}
