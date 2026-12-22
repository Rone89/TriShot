import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer
import QuartzCore

/// Intercepts hardware Volume Up / Volume Down button presses to trigger the camera shutter
/// while suppressing the system volume HUD via an off-screen `MPVolumeView`.
/// Coordinates AVAudioSession seamlessly with microphone recording (`.playAndRecord` +
/// `[.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]`) so volume shutter and
/// Live Photo / video audio recording never conflict.
@MainActor
final class VolumeShutterController: NSObject {
    var onShutterTriggered: (() -> Void)?

    private weak var hostVolumeView: MPVolumeView?
    private var volumeObservation: NSKeyValueObservation?
    private var isActive = false
    private var prefersRecordingAudioCategory = false
    private var baselineVolume: Float = 0.5
    private var originalUserVolume: Float?
    private var suppressUntil: CFTimeInterval = 0
    private var lastTriggerTime: CFTimeInterval = 0

    private let triggerThrottleSeconds: CFTimeInterval = 0.45

    func attachVolumeView(_ view: MPVolumeView) {
        self.hostVolumeView = view
    }

    /// Updates whether the active camera session requires microphone input (`.playAndRecord`).
    /// Reconfigures `AVAudioSession` safely while suppressing false volume-delta shutter triggers.
    func setRecordingAudioEnabled(_ enabled: Bool) {
        let authorized = (AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        let shouldUseRecord = enabled && authorized
        guard prefersRecordingAudioCategory != shouldUseRecord else { return }
        prefersRecordingAudioCategory = shouldUseRecord

        guard isActive else { return }
        suppressUntil = CACurrentMediaTime() + 0.40
        applyActiveAudioSessionCategory()

        // Re-sync baseline volume cleanly after category switch (playAndRecord vs ambient can map slightly differently)
        let newVol = AVAudioSession.sharedInstance().outputVolume
        if newVol > 0.06 && newVol < 0.94 {
            baselineVolume = newVol
        } else {
            baselineVolume = 0.5
            setSystemVolumeSilently(baselineVolume)
        }
    }

    func setActive(_ active: Bool) {
        if active {
            activateIfNeeded()
        } else {
            deactivate()
        }
    }

    private func applyActiveAudioSessionCategory() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            if prefersRecordingAudioCategory {
                #if compiler(>=6.2)
                let btOption: AVAudioSession.CategoryOptions = .allowBluetoothHFP
                #else
                let btOption: AVAudioSession.CategoryOptions = .allowBluetooth
                #endif
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: .videoRecording,
                    options: [.defaultToSpeaker, btOption, .mixWithOthers]
                )
            } else {
                try audioSession.setCategory(.ambient, options: [.mixWithOthers])
            }
            try audioSession.setActive(true)
        } catch {
            // Graceful fallback to ambient so volume shutter still works even if mic route fails
            try? audioSession.setCategory(.ambient, options: [.mixWithOthers])
            try? audioSession.setActive(true)
        }
    }

    private func activateIfNeeded() {
        guard !isActive else { return }
        isActive = true

        applyActiveAudioSessionCategory()

        let audioSession = AVAudioSession.sharedInstance()
        let currentVol = audioSession.outputVolume
        originalUserVolume = currentVol

        // Keep baseline safely inside [0.20, 0.80] so pressing either Volume+ or Volume- always emits a delta
        if currentVol <= 0.06 || currentVol >= 0.94 {
            baselineVolume = 0.5
            suppressUntil = CACurrentMediaTime() + 0.35
            setSystemVolumeSilently(baselineVolume)
        } else {
            baselineVolume = currentVol
            suppressUntil = CACurrentMediaTime() + 0.25
        }

        volumeObservation = audioSession.observe(\.outputVolume, options: [.new, .old]) { [weak self] _, change in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                guard let newVal = change.newValue else { return }
                let oldVal = change.oldValue ?? self.baselineVolume
                self.handleVolumeChanged(from: oldVal, to: newVal)
            }
        }
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        volumeObservation?.invalidate()
        volumeObservation = nil

        // Restore original user volume if we had nudged it away from 0.0 or 1.0
        if let original = originalUserVolume {
            let current = AVAudioSession.sharedInstance().outputVolume
            if abs(current - original) > 0.02 {
                setSystemVolumeSilently(original)
            }
            originalUserVolume = nil
        }

        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            // Safe to ignore if other audio is playing
        }
    }

    private func handleVolumeChanged(from oldVal: Float, to newVal: Float) {
        let now = CACurrentMediaTime()
        guard now >= suppressUntil else { return }
        guard abs(newVal - oldVal) > 0.001 else { return }

        // Always silently restore volume back to safe mid-range baseline so neither button hits a ceiling
        suppressUntil = now + 0.25
        setSystemVolumeSilently(baselineVolume)

        // Throttle rapid hardware presses (0.45s debounce)
        guard now - lastTriggerTime >= triggerThrottleSeconds else { return }
        lastTriggerTime = now
        onShutterTriggered?()
    }

    private func setSystemVolumeSilently(_ target: Float) {
        let clamped = max(0.0, min(1.0, target))
        DispatchQueue.main.async { [weak self] in
            guard let volumeView = self?.hostVolumeView else { return }
            if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
                slider.setValue(clamped, animated: false)
                slider.sendActions(for: .valueChanged)
            }
        }
    }
}

/// Invisible off-screen SwiftUI bridge hosting `MPVolumeView` in the active window hierarchy
/// so iOS suppresses the native volume overlay while the camera is active.
struct VolumeShutterHostView: UIViewRepresentable {
    let controller: VolumeShutterController
    let isActive: Bool

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        container.backgroundColor = .clear
        container.isUserInteractionEnabled = false

        let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 100, height: 40))
        volumeView.alpha = 0.01
        volumeView.isHidden = false
        container.addSubview(volumeView)

        controller.attachVolumeView(volumeView)
        controller.setActive(isActive)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let volumeView = uiView.subviews.compactMap({ $0 as? MPVolumeView }).first {
            controller.attachVolumeView(volumeView)
        }
        controller.setActive(isActive)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        // Deactivation is handled cleanly through controller lifecycle in ContentView
    }
}
