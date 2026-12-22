import Foundation
import CoreVideo
import CoreMedia
import simd
import os

/// Lock-protected ring-buffer PTS synchronizer (depth = 4 per camera).
/// Guarantees zero shutter lag (ZSL) by selecting the triplet with minimum
/// `max(pts) - min(pts)` across the three concurrently running streams,
/// absorbing 1–2 frame stabilization buffering phase offsets safely without
/// exhausting MultiCam's pixel buffer pools, and supplying recent per-lens
/// burst frames (~100–130ms) for anti-ghosting temporal denoising.
final class TriShotFrameSynchronizer {
    private struct BufferedFrame {
        let pixelBuffer: CVPixelBuffer
        let pts: CMTime
        let isBT601: Bool
        let iso: Float

        var rawSample: RawYUVFrameSample {
            RawYUVFrameSample(pixelBuffer: pixelBuffer, pts: pts, isBT601: isBT601, iso: iso)
        }
    }

    private let maxDepth = 4
    private var lock = os_unfair_lock_s()

    private var teleBuffer: [BufferedFrame] = []
    private var wideBuffer: [BufferedFrame] = []
    private var ultraWideBuffer: [BufferedFrame] = []

    /// Push a freshly captured frame into its slot's depth-4 ring buffer.
    func push(slot: LensSlot, pixelBuffer: CVPixelBuffer, pts: CMTime, isBT601: Bool, iso: Float) {
        let entry = BufferedFrame(pixelBuffer: pixelBuffer, pts: pts, isBT601: isBT601, iso: max(25.0, iso))
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        switch slot {
        case .tele:
            teleBuffer.append(entry)
            if teleBuffer.count > maxDepth {
                teleBuffer.removeFirst(teleBuffer.count - maxDepth)
            }
        case .wide:
            wideBuffer.append(entry)
            if wideBuffer.count > maxDepth {
                wideBuffer.removeFirst(wideBuffer.count - maxDepth)
            }
        case .ultraWide:
            ultraWideBuffer.append(entry)
            if ultraWideBuffer.count > maxDepth {
                ultraWideBuffer.removeFirst(ultraWideBuffer.count - maxDepth)
            }
        }
    }

    /// Release all retained pixel buffers (e.g. when stopping the capture session).
    func reset() {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        teleBuffer.removeAll(keepingCapacity: true)
        wideBuffer.removeAll(keepingCapacity: true)
        ultraWideBuffer.removeAll(keepingCapacity: true)
    }

    /// Low-latency snapshot for 30fps live preview rendering.
    func latestPreviewFrames(
        tier: CaptureTier,
        sessionProfile: CaptureSessionProfile = .tripleRear,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        teleFallbackActive: Bool,
        teleFallbackZoom: Float,
        frontNeedsShaderMirror: Bool = false,
        gains: (tele: Float, wide: Float, ultraWide: Float),
        colorBalances: (tele: SIMD3<Float>, wide: SIMD3<Float>, ultraWide: SIMD3<Float>)
    ) -> SynchronizedFrameSet? {
        os_unfair_lock_lock(&lock)
        let latestTele = teleBuffer.last
        let latestWide = wideBuffer.last
        let latestUltra = ultraWideBuffer.last
        os_unfair_lock_unlock(&lock)

        guard let wide = latestWide else { return nil }
        return buildFrameSet(
            tier: tier,
            sessionProfile: sessionProfile,
            dualHasUltraWide: dualHasUltraWide,
            dualHasTele: dualHasTele,
            teleFallbackActive: teleFallbackActive,
            teleFallbackZoom: teleFallbackZoom,
            frontNeedsShaderMirror: frontNeedsShaderMirror,
            gains: gains,
            colorBalances: colorBalances,
            teleCandidate: latestTele,
            wideCandidate: wide,
            ultraCandidate: latestUltra,
            deltaMs: 0
        )
    }

    /// Zero-shutter-lag capture returning the synchronized primary triplet alone.
    func captureSynchronizedFrames(
        tier: CaptureTier,
        sessionProfile: CaptureSessionProfile = .tripleRear,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        teleFallbackActive: Bool,
        teleFallbackZoom: Float,
        frontNeedsShaderMirror: Bool = false,
        gains: (tele: Float, wide: Float, ultraWide: Float),
        colorBalances: (tele: SIMD3<Float>, wide: SIMD3<Float>, ultraWide: SIMD3<Float>)
    ) -> SynchronizedFrameSet? {
        captureSynchronizedBurst(
            tier: tier,
            sessionProfile: sessionProfile,
            dualHasUltraWide: dualHasUltraWide,
            dualHasTele: dualHasTele,
            teleFallbackActive: teleFallbackActive,
            teleFallbackZoom: teleFallbackZoom,
            frontNeedsShaderMirror: frontNeedsShaderMirror,
            gains: gains,
            colorBalances: colorBalances
        )?.primary
    }

    /// Zero-shutter-lag capture returning the PTS-aligned primary triplet plus up to 3
    /// adjacent frames (~100-130ms) per lens for anti-ghosting multi-frame temporal denoise.
    func captureSynchronizedBurst(
        tier: CaptureTier,
        sessionProfile: CaptureSessionProfile = .tripleRear,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        teleFallbackActive: Bool,
        teleFallbackZoom: Float,
        frontNeedsShaderMirror: Bool = false,
        gains: (tele: Float, wide: Float, ultraWide: Float),
        colorBalances: (tele: SIMD3<Float>, wide: SIMD3<Float>, ultraWide: SIMD3<Float>)
    ) -> SynchronizedBurstFrameSet? {
        os_unfair_lock_lock(&lock)
        let teles = teleBuffer
        let wides = wideBuffer
        let ultras = ultraWideBuffer
        os_unfair_lock_unlock(&lock)

        guard !wides.isEmpty else { return nil }

        let chosenTele: BufferedFrame?
        let chosenWide: BufferedFrame
        let chosenUltra: BufferedFrame?
        let effectiveTier: CaptureTier
        let effectiveDualUW: Bool
        let effectiveDualTele: Bool
        let effectiveTeleFallback: Bool
        let deltaMs: Double

        switch tier {
        case .tripleCam:
            if !teleFallbackActive, !teles.isEmpty, !ultras.isEmpty {
                var bestSpread = Double.greatestFiniteMagnitude
                var bestMaxSec = -Double.greatestFiniteMagnitude
                var bestTriplet: (BufferedFrame, BufferedFrame, BufferedFrame)?

                for t in teles {
                    let tSec = CMTimeGetSeconds(t.pts)
                    for w in wides {
                        let wSec = CMTimeGetSeconds(w.pts)
                        for u in ultras {
                            let uSec = CMTimeGetSeconds(u.pts)
                            let minSec = min(tSec, min(wSec, uSec))
                            let maxSec = max(tSec, max(wSec, uSec))
                            let spread = maxSec - minSec
                            if spread < bestSpread - 0.0005 || (abs(spread - bestSpread) <= 0.0005 && maxSec > bestMaxSec) {
                                bestSpread = spread
                                bestMaxSec = maxSec
                                bestTriplet = (t, w, u)
                            }
                        }
                    }
                }

                if let (t, w, u) = bestTriplet {
                    chosenTele = t
                    chosenWide = w
                    chosenUltra = u
                    effectiveTier = .tripleCam
                    effectiveDualUW = true
                    effectiveDualTele = true
                    effectiveTeleFallback = false
                    deltaMs = max(0, bestSpread * 1000.0)
                } else {
                    chosenTele = nil
                    chosenWide = wides[wides.count - 1]
                    chosenUltra = nil
                    effectiveTier = .singleCam
                    effectiveDualUW = false
                    effectiveDualTele = false
                    effectiveTeleFallback = true
                    deltaMs = 0
                }
            } else if !ultras.isEmpty {
                let (w, u, dMs) = bestPair(first: wides, second: ultras)
                chosenTele = nil
                chosenWide = w
                chosenUltra = u
                effectiveTier = .tripleCam
                effectiveDualUW = true
                effectiveDualTele = true
                effectiveTeleFallback = true
                deltaMs = dMs
            } else {
                chosenTele = nil
                chosenWide = wides[wides.count - 1]
                chosenUltra = nil
                effectiveTier = .singleCam
                effectiveDualUW = false
                effectiveDualTele = false
                effectiveTeleFallback = true
                deltaMs = 0
            }

        case .dualCam:
            if dualHasUltraWide, !ultras.isEmpty {
                let (w, u, dMs) = bestPair(first: wides, second: ultras)
                chosenTele = nil
                chosenWide = w
                chosenUltra = u
                effectiveTier = .dualCam
                effectiveDualUW = true
                effectiveDualTele = false
                effectiveTeleFallback = true
                deltaMs = dMs
            } else if dualHasTele, !teleFallbackActive, !teles.isEmpty {
                let (w, t, dMs) = bestPair(first: wides, second: teles)
                chosenTele = t
                chosenWide = w
                chosenUltra = nil
                effectiveTier = .dualCam
                effectiveDualUW = false
                effectiveDualTele = true
                effectiveTeleFallback = false
                deltaMs = dMs
            } else {
                chosenTele = nil
                chosenWide = wides[wides.count - 1]
                chosenUltra = nil
                effectiveTier = .singleCam
                effectiveDualUW = false
                effectiveDualTele = false
                effectiveTeleFallback = true
                deltaMs = 0
            }

        case .dualFrontBack:
            if !teles.isEmpty {
                let (w, f, dMs) = bestPair(first: wides, second: teles)
                chosenTele = f
                chosenWide = w
                chosenUltra = nil
                effectiveTier = .dualFrontBack
                effectiveDualUW = false
                effectiveDualTele = true
                effectiveTeleFallback = false
                deltaMs = dMs
            } else {
                chosenTele = nil
                chosenWide = wides[wides.count - 1]
                chosenUltra = nil
                effectiveTier = .singleCam
                effectiveDualUW = false
                effectiveDualTele = false
                effectiveTeleFallback = true
                deltaMs = 0
            }

        case .singleCam:
            chosenTele = nil
            chosenWide = wides[wides.count - 1]
            chosenUltra = nil
            effectiveTier = .singleCam
            effectiveDualUW = false
            effectiveDualTele = false
            effectiveTeleFallback = true
            deltaMs = 0
        }

        let primary = buildFrameSet(
            tier: effectiveTier,
            sessionProfile: sessionProfile,
            dualHasUltraWide: effectiveDualUW,
            dualHasTele: effectiveDualTele,
            teleFallbackActive: effectiveTeleFallback,
            teleFallbackZoom: teleFallbackZoom,
            frontNeedsShaderMirror: frontNeedsShaderMirror,
            gains: gains,
            colorBalances: colorBalances,
            teleCandidate: chosenTele,
            wideCandidate: chosenWide,
            ultraCandidate: chosenUltra,
            deltaMs: deltaMs
        )

        let rawWideNeighbors = extractNeighborSamples(from: wides, anchor: chosenWide)
        let isDualRearTeleMapped = (sessionProfile == .dualRear && effectiveTier == .dualCam && !effectiveDualUW && effectiveDualTele)
        let wideNeighbors: [RawYUVFrameSample] = {
            if isDualRearTeleMapped, let t = chosenTele {
                return extractNeighborSamples(from: teles, anchor: t)
            }
            return rawWideNeighbors
        }()
        let teleNeighbors: [RawYUVFrameSample] = {
            if let t = chosenTele, !primary.tele.isCroppedFallback {
                return extractNeighborSamples(from: teles, anchor: t)
            }
            return rawWideNeighbors
        }()
        let ultraNeighbors: [RawYUVFrameSample] = {
            if isDualRearTeleMapped {
                return rawWideNeighbors
            }
            if let u = chosenUltra, !primary.ultraWide.isCroppedFallback {
                return extractNeighborSamples(from: ultras, anchor: u)
            }
            return rawWideNeighbors
        }()

        return SynchronizedBurstFrameSet(
            primary: primary,
            teleHistory: teleNeighbors,
            wideHistory: wideNeighbors,
            ultraWideHistory: ultraNeighbors
        )
    }

    // MARK: - Helpers

    /// Collects up to 3 neighboring frames from the same lens ring buffer (excluding anchor),
    /// ordered by temporal proximity to the anchor PTS.
    private func extractNeighborSamples(
        from buffer: [BufferedFrame],
        anchor: BufferedFrame
    ) -> [RawYUVFrameSample] {
        let anchorSec = CMTimeGetSeconds(anchor.pts)
        let others = buffer.filter { candidate in
            candidate.pixelBuffer !== anchor.pixelBuffer && abs(CMTimeGetSeconds(candidate.pts) - anchorSec) > 0.0005
        }
        let sorted = others.sorted { lhs, rhs in
            abs(CMTimeGetSeconds(lhs.pts) - anchorSec) < abs(CMTimeGetSeconds(rhs.pts) - anchorSec)
        }
        return sorted.prefix(3).map { $0.rawSample }
    }

    private func bestPair(
        first: [BufferedFrame],
        second: [BufferedFrame]
    ) -> (BufferedFrame, BufferedFrame, Double) {
        var bestDiff = Double.greatestFiniteMagnitude
        var bestMaxSec = -Double.greatestFiniteMagnitude
        var bestA = first[first.count - 1]
        var bestB = second[second.count - 1]

        for a in first {
            let aSec = CMTimeGetSeconds(a.pts)
            for b in second {
                let bSec = CMTimeGetSeconds(b.pts)
                let diff = abs(aSec - bSec)
                let maxSec = max(aSec, bSec)
                if diff < bestDiff - 0.0005 || (abs(diff - bestDiff) <= 0.0005 && maxSec > bestMaxSec) {
                    bestDiff = diff
                    bestMaxSec = maxSec
                    bestA = a
                    bestB = b
                }
            }
        }
        return (bestA, bestB, max(0, bestDiff * 1000.0))
    }

    private func buildFrameSet(
        tier: CaptureTier,
        sessionProfile: CaptureSessionProfile,
        dualHasUltraWide: Bool,
        dualHasTele: Bool,
        teleFallbackActive: Bool,
        teleFallbackZoom: Float,
        frontNeedsShaderMirror: Bool,
        gains: (tele: Float, wide: Float, ultraWide: Float),
        colorBalances: (tele: SIMD3<Float>, wide: SIMD3<Float>, ultraWide: SIMD3<Float>),
        teleCandidate: BufferedFrame?,
        wideCandidate: BufferedFrame,
        ultraCandidate: BufferedFrame?,
        deltaMs: Double
    ) -> SynchronizedFrameSet {
        let now = Date()

        switch tier {
        case .tripleCam:
            let telePacket: SlotFramePacket
            if !teleFallbackActive, let t = teleCandidate {
                telePacket = SlotFramePacket(
                    pixelBuffer: t.pixelBuffer,
                    pts: t.pts,
                    isBT601: t.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.tele,
                    colorBalance: colorBalances.tele,
                    isCroppedFallback: false,
                    iso: t.iso
                )
            } else {
                telePacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: max(1.5, teleFallbackZoom),
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso
                )
            }

            let widePacket = SlotFramePacket(
                pixelBuffer: wideCandidate.pixelBuffer,
                pts: wideCandidate.pts,
                isBT601: wideCandidate.isBT601,
                zoomFactor: 1.0,
                exposureGain: gains.wide,
                colorBalance: colorBalances.wide,
                isCroppedFallback: false,
                iso: wideCandidate.iso
            )

            let ultraPacket: SlotFramePacket
            if let u = ultraCandidate {
                ultraPacket = SlotFramePacket(
                    pixelBuffer: u.pixelBuffer,
                    pts: u.pts,
                    isBT601: u.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.ultraWide,
                    colorBalance: colorBalances.ultraWide,
                    isCroppedFallback: false,
                    iso: u.iso
                )
            } else {
                ultraPacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso
                )
            }

            return SynchronizedFrameSet(
                tele: telePacket,
                wide: widePacket,
                ultraWide: ultraPacket,
                deltaMs: deltaMs,
                captureTime: now
            )

        case .dualCam:
            if dualHasUltraWide, let u = ultraCandidate {
                let telePacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 3.0,
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso
                )
                let widePacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: false,
                    iso: wideCandidate.iso
                )
                let ultraPacket = SlotFramePacket(
                    pixelBuffer: u.pixelBuffer,
                    pts: u.pts,
                    isBT601: u.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.ultraWide,
                    colorBalance: colorBalances.ultraWide,
                    isCroppedFallback: false,
                    iso: u.iso
                )
                return SynchronizedFrameSet(
                    tele: telePacket,
                    wide: widePacket,
                    ultraWide: ultraPacket,
                    deltaMs: deltaMs,
                    captureTime: now
                )
            } else if dualHasTele, !teleFallbackActive, let t = teleCandidate {
                if sessionProfile == .dualRear {
                    // 2-slot rear dual layout reads `.wide` (slot 0) and `.ultraWide` (slot 1):
                    // deliver native Telephoto + native Wide with zero digital crop.
                    let teleNative = SlotFramePacket(
                        pixelBuffer: t.pixelBuffer,
                        pts: t.pts,
                        isBT601: t.isBT601,
                        zoomFactor: 1.0,
                        exposureGain: gains.tele,
                        colorBalance: colorBalances.tele,
                        isCroppedFallback: false,
                        iso: t.iso
                    )
                    let wideNative = SlotFramePacket(
                        pixelBuffer: wideCandidate.pixelBuffer,
                        pts: wideCandidate.pts,
                        isBT601: wideCandidate.isBT601,
                        zoomFactor: 1.0,
                        exposureGain: gains.wide,
                        colorBalance: colorBalances.wide,
                        isCroppedFallback: false,
                        iso: wideCandidate.iso
                    )
                    return SynchronizedFrameSet(
                        tele: teleNative,
                        wide: teleNative,
                        ultraWide: wideNative,
                        deltaMs: deltaMs,
                        captureTime: now
                    )
                }

                let telePacket = SlotFramePacket(
                    pixelBuffer: t.pixelBuffer,
                    pts: t.pts,
                    isBT601: t.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.tele,
                    colorBalance: colorBalances.tele,
                    isCroppedFallback: false,
                    iso: t.iso
                )
                let widePacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 1.5,
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso
                )
                let ultraPacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: gains.wide,
                    colorBalance: colorBalances.wide,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso
                )
                return SynchronizedFrameSet(
                    tele: telePacket,
                    wide: widePacket,
                    ultraWide: ultraPacket,
                    deltaMs: deltaMs,
                    captureTime: now
                )
            } else {
                return buildSingleCamFrameSet(
                    wideCandidate: wideCandidate,
                    now: now,
                    isDedicatedSingle: (sessionProfile == .singleRear)
                )
            }

        case .dualFrontBack:
            let neutral = SIMD3<Float>(1, 1, 1)
            let rearPacket = SlotFramePacket(
                pixelBuffer: wideCandidate.pixelBuffer,
                pts: wideCandidate.pts,
                isBT601: wideCandidate.isBT601,
                zoomFactor: 1.0,
                exposureGain: 1.0,
                colorBalance: neutral,
                isCroppedFallback: false,
                iso: wideCandidate.iso,
                mirrorX: false
            )
            let frontPacket: SlotFramePacket
            if let f = teleCandidate {
                frontPacket = SlotFramePacket(
                    pixelBuffer: f.pixelBuffer,
                    pts: f.pts,
                    isBT601: f.isBT601,
                    zoomFactor: 1.0,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    isCroppedFallback: false,
                    iso: f.iso,
                    mirrorX: frontNeedsShaderMirror
                )
            } else {
                frontPacket = SlotFramePacket(
                    pixelBuffer: wideCandidate.pixelBuffer,
                    pts: wideCandidate.pts,
                    isBT601: wideCandidate.isBT601,
                    zoomFactor: 1.5,
                    exposureGain: 1.0,
                    colorBalance: neutral,
                    isCroppedFallback: true,
                    iso: wideCandidate.iso,
                    mirrorX: false
                )
            }
            return SynchronizedFrameSet(
                tele: frontPacket,
                wide: rearPacket,
                ultraWide: rearPacket,
                deltaMs: deltaMs,
                captureTime: now
            )

        case .singleCam:
            return buildSingleCamFrameSet(
                wideCandidate: wideCandidate,
                now: now,
                isDedicatedSingle: (sessionProfile == .singleRear)
            )
        }
    }

    private func buildSingleCamFrameSet(
        wideCandidate: BufferedFrame,
        now: Date,
        isDedicatedSingle: Bool
    ) -> SynchronizedFrameSet {
        let neutral = SIMD3<Float>(1, 1, 1)
        if isDedicatedSingle {
            let nativeWide = SlotFramePacket(
                pixelBuffer: wideCandidate.pixelBuffer,
                pts: wideCandidate.pts,
                isBT601: wideCandidate.isBT601,
                zoomFactor: 1.0,
                exposureGain: 1.0,
                colorBalance: neutral,
                isCroppedFallback: false,
                iso: wideCandidate.iso
            )
            return SynchronizedFrameSet(
                tele: nativeWide,
                wide: nativeWide,
                ultraWide: nativeWide,
                deltaMs: 0,
                captureTime: now
            )
        }

        let telePacket = SlotFramePacket(
            pixelBuffer: wideCandidate.pixelBuffer,
            pts: wideCandidate.pts,
            isBT601: wideCandidate.isBT601,
            zoomFactor: 4.0,
            exposureGain: 1.0,
            colorBalance: neutral,
            isCroppedFallback: true,
            iso: wideCandidate.iso
        )
        let widePacket = SlotFramePacket(
            pixelBuffer: wideCandidate.pixelBuffer,
            pts: wideCandidate.pts,
            isBT601: wideCandidate.isBT601,
            zoomFactor: 2.0,
            exposureGain: 1.0,
            colorBalance: neutral,
            isCroppedFallback: true,
            iso: wideCandidate.iso
        )
        let ultraPacket = SlotFramePacket(
            pixelBuffer: wideCandidate.pixelBuffer,
            pts: wideCandidate.pts,
            isBT601: wideCandidate.isBT601,
            zoomFactor: 1.0,
            exposureGain: 1.0,
            colorBalance: neutral,
            isCroppedFallback: true,
            iso: wideCandidate.iso
        )
        return SynchronizedFrameSet(
            tele: telePacket,
            wide: widePacket,
            ultraWide: ultraPacket,
            deltaMs: 0,
            captureTime: now
        )
    }
}
