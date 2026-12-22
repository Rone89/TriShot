import Foundation
import Metal
import MetalKit
import CoreVideo
import CoreGraphics
import CoreLocation
import ImageIO
import UniformTypeIdentifiers
import UIKit
import simd
import os

/// Swift-side mirror of `SlotUniforms` in TriShotShaders.metal (80 bytes, 16-byte aligned).
private struct SlotUniformsMetal {
    var windowRect: SIMD4<Float>
    var colorBalance: SIMD4<Float>
    var rawSize: SIMD2<Float>
    var cropOffset: SIMD2<Float>
    var zoomFactor: Float
    var extraZoom: Float
    var exposureGain: Float
    var iso: Float
    var isBT601: UInt32
    var rawIsLandscape: UInt32
    var enableChromaDenoise: UInt32
    var mirrorX: UInt32 = 0
}

/// Swift-side mirror of `TriShotUniforms` in TriShotShaders.metal (320 bytes, 16-byte aligned).
private struct TriShotUniformsMetal {
    var slot0: SlotUniformsMetal
    var slot1: SlotUniformsMetal
    var slot2: SlotUniformsMetal
    var canvasSize: SIMD2<Float>
    var grainSeed: Float
    var filmPreset: UInt32
    var filmFrameEnabled: UInt32
    var hasFilmFrameTex: UInt32
    var filterIntensity: Float
    var blackMistStrength: Float
    var lightLeakEnabled: UInt32
    var lightLeakSeed: Float
    var useCustomLUT: UInt32 = 0
    var lutSize: Float = 2.0
    var lutDomainMin: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 0)
    var lutDomainMax: SIMD4<Float> = SIMD4<Float>(1, 1, 1, 0)
}

/// Swift-side mirror of `TemporalFuseUniforms` in TriShotShaders.metal (32 bytes, 16-byte aligned).
private struct TemporalFuseUniformsMetal {
    var rawSize: SIMD2<Float>
    var iso: Float
    var frameCount: UInt32
    var isBT601Mask: UInt32
    var _pad0: UInt32 = 0
    var _pad1: SIMD2<Float> = .zero
}

/// Swift-side mirror of `UprightCopyUniforms` in TriShotShaders.metal (16 bytes, 16-byte aligned).
private struct UprightCopyUniformsMetal {
    var rawIsLandscape: UInt32
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

/// Export output payload returned by Metal offscreen rendering, optionally carrying
/// the 3 unfiltered, borderless upright `EditableSlotImage`s for post-capture lossless editing.
struct ActionSnapExportResult: @unchecked Sendable {
    let image: UIImage
    let jpegData: Data
    let width: Int
    let height: Int
    let rawSlots: (tele: EditableSlotImage, wide: EditableSlotImage, ultraWide: EditableSlotImage)?
}

/// Unified Metal renderer driving:
/// 1. 30fps zero-copy YUV live viewfinder (`trishotFragment`)
/// 2. Low-overhead Live Photo & 3-frame video composite frame encoding (`renderCompositeFrame`)
/// 3. Multi-frame anti-ghosting temporal denoise + shadow chroma bilateral denoise export (`renderExportJPEG`)
/// 4. High-Quality sequential 3-lens still photo export (`renderHighQualityExportJPEG`)
final class TriShotRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    private struct OverlayCacheKey: Hashable {
        let frameStyle: FrameStyle
        let layoutMode: LayoutMode
        let preset: FilmPreset
        let customLUTName: String?
        let dateStampText: String?
        let locationFocalStampText: String?
        let cinemaSubtitle: String?
        let sizeOption: ExportSizeOption
    }

    private struct CachedCustomLUT {
        let texture: MTLTexture
        let size: Float
        let domainMin: SIMD3<Float>
        let domainMax: SIMD3<Float>
    }

    private struct EditTextureCacheEntry {
        let sourceID: UUID
        let teleTex: MTLTexture
        let wideTex: MTLTexture
        let ultraTex: MTLTexture
    }

    /// Lightweight resolution used for smooth, low-memory live viewfinder, Live Photo, & video border compositing.
    private static let previewBorderOption: ExportSizeOption = .compact
    private static let maxPreviewCacheEntries = 8
    private static let maxExportCacheEntries = 2

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let yuvPipelineState: MTLRenderPipelineState
    private let rgbaPipelineState: MTLRenderPipelineState
    private let temporalFusePipelineState: MTLRenderPipelineState
    private let uprightCopyPipelineState: MTLRenderPipelineState
    private let fallbackLUT3DTexture: MTLTexture
    private var textureCache: CVMetalTextureCache?

    private var stateLock = os_unfair_lock_s()
    private var latestFrameSet: SynchronizedFrameSet?
    private var renderSettings = TriShotRenderSettings()
    private var overlayCache: [OverlayCacheKey: MTLTexture] = [:]
    private var previewLRUOrder: [OverlayCacheKey] = []
    private var exportLRUOrder: [OverlayCacheKey] = []
    private var inFlightKeys: Set<OverlayCacheKey> = []
    private var lastReadyPreviewTexture: (style: FrameStyle, layout: LayoutMode, texture: MTLTexture)?
    private var customLUTCache: [UUID: CachedCustomLUT] = [:]
    private var inFlightLUTIDs: Set<UUID> = []
    private var editTextureCache: EditTextureCacheEntry?
    private let filmFrameQueue = DispatchQueue(label: "com.trishot.render.filmframe", qos: .userInitiated)
    private let lutLoadQueue = DispatchQueue(label: "com.trishot.render.lut3d", qos: .userInitiated)
    private var previewTick: Float = 0
    private var memoryWarningObserver: NSObjectProtocol?

    private weak var boundView: MTKView?

    override init() {
        guard let metalDevice = MTLCreateSystemDefaultDevice(),
              let queue = metalDevice.makeCommandQueue(),
              let library = metalDevice.makeDefaultLibrary(),
              let vertFn = library.makeFunction(name: "trishotVertex"),
              let yuvFragFn = library.makeFunction(name: "trishotFragment"),
              let rgbaFragFn = library.makeFunction(name: "trishotCompositeRGBAFragment"),
              let fuseFragFn = library.makeFunction(name: "trishotTemporalFuseFragment"),
              let uprightFragFn = library.makeFunction(name: "trishotUprightCopyFragment") else {
            fatalError("Failed to initialize Metal pipeline for TriShot.")
        }

        self.device = metalDevice
        self.commandQueue = queue

        let yuvDesc = MTLRenderPipelineDescriptor()
        yuvDesc.vertexFunction = vertFn
        yuvDesc.fragmentFunction = yuvFragFn
        yuvDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let rgbaDesc = MTLRenderPipelineDescriptor()
        rgbaDesc.vertexFunction = vertFn
        rgbaDesc.fragmentFunction = rgbaFragFn
        rgbaDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        let fuseDesc = MTLRenderPipelineDescriptor()
        fuseDesc.vertexFunction = vertFn
        fuseDesc.fragmentFunction = fuseFragFn
        fuseDesc.colorAttachments[0].pixelFormat = .rgba16Float

        let uprightDesc = MTLRenderPipelineDescriptor()
        uprightDesc.vertexFunction = vertFn
        uprightDesc.fragmentFunction = uprightFragFn
        uprightDesc.colorAttachments[0].pixelFormat = .bgra8Unorm

        do {
            self.yuvPipelineState = try metalDevice.makeRenderPipelineState(descriptor: yuvDesc)
            self.rgbaPipelineState = try metalDevice.makeRenderPipelineState(descriptor: rgbaDesc)
            self.temporalFusePipelineState = try metalDevice.makeRenderPipelineState(descriptor: fuseDesc)
            self.uprightCopyPipelineState = try metalDevice.makeRenderPipelineState(descriptor: uprightDesc)
        } catch {
            fatalError("Failed to compile TriShot Metal render pipelines: \(error)")
        }

        guard let identityLUT = Self.makeIdentity3DLUTTexture(device: metalDevice) else {
            fatalError("Failed to allocate fallback 3D LUT texture.")
        }
        self.fallbackLUT3DTexture = identityLUT

        super.init()

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, metalDevice, nil, &textureCache)

        if renderSettings.needsOverlayTexture {
            ensureOverlayCachedAsync(for: makeOverlayKey(settings: renderSettings, sizeOption: Self.previewBorderOption))
        }

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.purgeInactiveBorderCache()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func attach(to view: MTKView) {
        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.038, alpha: 1.0)
        view.delegate = self
        self.boundView = view
    }

    func updateSettings(_ settings: TriShotRenderSettings) {
        os_unfair_lock_lock(&stateLock)
        let geometryChanged = (renderSettings.frameStyle != settings.frameStyle || renderSettings.layoutMode != settings.layoutMode)
        renderSettings = settings
        if geometryChanged {
            lastReadyPreviewTexture = nil
        }
        os_unfair_lock_unlock(&stateLock)

        if settings.needsOverlayTexture {
            ensureOverlayCachedAsync(for: makeOverlayKey(settings: settings, sizeOption: Self.previewBorderOption))
        }
        if let lut = settings.customLUT {
            ensureCustomLUTCachedAsync(lut)
        }

        DispatchQueue.main.async { [weak self] in
            self?.boundView?.setNeedsDisplay()
        }
    }

    func evictCustomLUT(id: UUID) {
        os_unfair_lock_lock(&stateLock)
        customLUTCache.removeValue(forKey: id)
        inFlightLUTIDs.remove(id)
        os_unfair_lock_unlock(&stateLock)
    }

    // MARK: - Custom .cube 3D LUT Metal Texture Cache

    private static func makeIdentity3DLUTTexture(device: MTLDevice) -> MTLTexture? {
        let size = 2
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        // 2x2x2 identity cube (0.0 = 0x0000, 1.0 = 0x3C00)
        let zero: UInt16 = 0x0000
        let one: UInt16 = 0x3C00
        var voxels: [UInt16] = []
        voxels.reserveCapacity(size * size * size * 4)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    voxels.append(r == 0 ? zero : one)
                    voxels.append(g == 0 ? zero : one)
                    voxels.append(b == 0 ? zero : one)
                    voxels.append(one)
                }
            }
        }
        voxels.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: size * 4 * MemoryLayout<UInt16>.stride,
                bytesPerImage: size * size * 4 * MemoryLayout<UInt16>.stride
            )
        }
        return tex
    }

    private func build3DLUTTexture(from parsed: ParsedCubeLUT) -> CachedCustomLUT? {
        let n = parsed.size
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = n
        desc.height = n
        desc.depth = n
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        let bytesPerRow = n * 4 * MemoryLayout<UInt16>.stride
        let bytesPerImage = n * n * 4 * MemoryLayout<UInt16>.stride
        parsed.rgbaHalfData.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, n, n, n),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return CachedCustomLUT(
            texture: texture,
            size: Float(n),
            domainMin: parsed.domainMin,
            domainMax: parsed.domainMax
        )
    }

    private func ensureCustomLUTCachedAsync(_ selection: CustomLUTSelection) {
        os_unfair_lock_lock(&stateLock)
        let ready = (customLUTCache[selection.id] != nil)
        let loading = inFlightLUTIDs.contains(selection.id)
        if !ready && !loading {
            inFlightLUTIDs.insert(selection.id)
        }
        os_unfair_lock_unlock(&stateLock)

        guard !ready && !loading else { return }

        lutLoadQueue.async { [weak self] in
            guard let self else { return }
            let url = CustomLUTManager.fileURL(forFileName: selection.fileName)
            let parsed = try? CubeLUTParser.parse(fileURL: url)
            let cached = parsed.flatMap { self.build3DLUTTexture(from: $0) }

            os_unfair_lock_lock(&self.stateLock)
            self.inFlightLUTIDs.remove(selection.id)
            if let cached {
                self.customLUTCache[selection.id] = cached
            }
            os_unfair_lock_unlock(&self.stateLock)

            DispatchQueue.main.async {
                self.boundView?.setNeedsDisplay()
            }
        }
    }

    private func resolveCustomLUTForPreview(_ selection: CustomLUTSelection?) -> CachedCustomLUT? {
        guard let selection else { return nil }
        os_unfair_lock_lock(&stateLock)
        let existing = customLUTCache[selection.id]
        os_unfair_lock_unlock(&stateLock)
        if let existing {
            return existing
        }
        ensureCustomLUTCachedAsync(selection)
        return nil
    }

    private func resolveCustomLUTSynchronously(_ selection: CustomLUTSelection?) -> CachedCustomLUT? {
        guard let selection else { return nil }
        os_unfair_lock_lock(&stateLock)
        if let existing = customLUTCache[selection.id] {
            os_unfair_lock_unlock(&stateLock)
            return existing
        }
        os_unfair_lock_unlock(&stateLock)

        var resolved: CachedCustomLUT?
        lutLoadQueue.sync {
            os_unfair_lock_lock(&self.stateLock)
            if let existing = self.customLUTCache[selection.id] {
                resolved = existing
                os_unfair_lock_unlock(&self.stateLock)
                return
            }
            os_unfair_lock_unlock(&self.stateLock)

            let url = CustomLUTManager.fileURL(forFileName: selection.fileName)
            if let parsed = try? CubeLUTParser.parse(fileURL: url),
               let cached = self.build3DLUTTexture(from: parsed) {
                os_unfair_lock_lock(&self.stateLock)
                self.customLUTCache[selection.id] = cached
                os_unfair_lock_unlock(&self.stateLock)
                resolved = cached
            }
        }
        return resolved
    }

    func updateLiveFrameSet(_ frameSet: SynchronizedFrameSet) {
        os_unfair_lock_lock(&stateLock)
        latestFrameSet = frameSet
        previewTick = (previewTick + 0.07).truncatingRemainder(dividingBy: 100.0)
        os_unfair_lock_unlock(&stateLock)

        DispatchQueue.main.async { [weak self] in
            self?.boundView?.setNeedsDisplay()
        }
    }

    // MARK: - LRU Overlay Texture Cache (5 FrameStyles x Preset x Stamps x Resolution)

    private func makeOverlayKey(settings: TriShotRenderSettings, sizeOption: ExportSizeOption) -> OverlayCacheKey {
        OverlayCacheKey(
            frameStyle: settings.frameStyle,
            layoutMode: settings.layoutMode,
            preset: settings.filmPreset,
            customLUTName: settings.customLUT?.name,
            dateStampText: settings.effectiveDateStamp,
            locationFocalStampText: settings.combinedLocationFocalStamp,
            cinemaSubtitle: settings.effectiveSubtitle,
            sizeOption: sizeOption
        )
    }

    private func touchLRUKeyLocked(_ key: OverlayCacheKey) {
        if key.sizeOption == Self.previewBorderOption {
            previewLRUOrder.removeAll { $0 == key }
            previewLRUOrder.append(key)
            while previewLRUOrder.count > Self.maxPreviewCacheEntries {
                let evicted = previewLRUOrder.removeFirst()
                overlayCache.removeValue(forKey: evicted)
            }
        } else {
            exportLRUOrder.removeAll { $0 == key }
            exportLRUOrder.append(key)
            while exportLRUOrder.count > Self.maxExportCacheEntries {
                let evicted = exportLRUOrder.removeFirst()
                overlayCache.removeValue(forKey: evicted)
            }
        }
    }

    private func ensureOverlayCachedAsync(for key: OverlayCacheKey) {
        os_unfair_lock_lock(&stateLock)
        let alreadyReady = (overlayCache[key] != nil)
        let alreadyLoading = inFlightKeys.contains(key)
        if !alreadyReady && !alreadyLoading {
            inFlightKeys.insert(key)
        }
        os_unfair_lock_unlock(&stateLock)

        guard !alreadyReady && !alreadyLoading else { return }

        filmFrameQueue.async { [weak self] in
            guard let self else { return }
            let tex = TriShotFilmFrameGenerator.generateTexture(
                device: self.device,
                frameStyle: key.frameStyle,
                layoutMode: key.layoutMode,
                preset: key.preset,
                customLUTName: key.customLUTName,
                dateStampText: key.dateStampText,
                locationFocalStampText: key.locationFocalStampText,
                cinemaSubtitle: key.cinemaSubtitle,
                sizeOption: key.sizeOption
            )
            os_unfair_lock_lock(&self.stateLock)
            self.inFlightKeys.remove(key)
            if let tex {
                self.overlayCache[key] = tex
                self.touchLRUKeyLocked(key)
                if key.sizeOption == Self.previewBorderOption &&
                   self.renderSettings.frameStyle == key.frameStyle &&
                   self.renderSettings.layoutMode == key.layoutMode {
                    self.lastReadyPreviewTexture = (key.frameStyle, key.layoutMode, tex)
                }
            }
            os_unfair_lock_unlock(&self.stateLock)

            DispatchQueue.main.async {
                self.boundView?.setNeedsDisplay()
            }
        }
    }

    private func resolveOverlayTextureSynchronously(
        settings: TriShotRenderSettings,
        sizeOption: ExportSizeOption
    ) -> MTLTexture? {
        guard settings.needsOverlayTexture else { return nil }
        let key = makeOverlayKey(settings: settings, sizeOption: sizeOption)

        os_unfair_lock_lock(&stateLock)
        if let existing = overlayCache[key] {
            touchLRUKeyLocked(key)
            os_unfair_lock_unlock(&stateLock)
            return existing
        }
        os_unfair_lock_unlock(&stateLock)

        var generated: MTLTexture?
        filmFrameQueue.sync {
            os_unfair_lock_lock(&self.stateLock)
            if let cached = self.overlayCache[key] {
                self.touchLRUKeyLocked(key)
                generated = cached
                os_unfair_lock_unlock(&self.stateLock)
                return
            }
            os_unfair_lock_unlock(&self.stateLock)

            let tex = TriShotFilmFrameGenerator.generateTexture(
                device: self.device,
                frameStyle: key.frameStyle,
                layoutMode: key.layoutMode,
                preset: key.preset,
                customLUTName: key.customLUTName,
                dateStampText: key.dateStampText,
                locationFocalStampText: key.locationFocalStampText,
                cinemaSubtitle: key.cinemaSubtitle,
                sizeOption: key.sizeOption
            )
            os_unfair_lock_lock(&self.stateLock)
            if let tex {
                self.overlayCache[key] = tex
                self.touchLRUKeyLocked(key)
                if key.sizeOption == Self.previewBorderOption &&
                   self.renderSettings.frameStyle == key.frameStyle &&
                   self.renderSettings.layoutMode == key.layoutMode {
                    self.lastReadyPreviewTexture = (key.frameStyle, key.layoutMode, tex)
                }
            }
            generated = tex
            os_unfair_lock_unlock(&self.stateLock)
        }
        return generated
    }

    private func currentPreviewOverlayTexture(for settings: TriShotRenderSettings) -> MTLTexture? {
        guard settings.needsOverlayTexture else { return nil }
        let key = makeOverlayKey(settings: settings, sizeOption: Self.previewBorderOption)

        os_unfair_lock_lock(&stateLock)
        let exact = overlayCache[key]
        if let exact {
            touchLRUKeyLocked(key)
            lastReadyPreviewTexture = (settings.frameStyle, settings.layoutMode, exact)
        }
        let fallback = (lastReadyPreviewTexture?.style == settings.frameStyle && lastReadyPreviewTexture?.layout == settings.layoutMode)
            ? lastReadyPreviewTexture?.texture
            : nil
        os_unfair_lock_unlock(&stateLock)

        if exact == nil {
            ensureOverlayCachedAsync(for: key)
        }
        return exact ?? fallback
    }

    func clearEditTextureCache() {
        os_unfair_lock_lock(&stateLock)
        editTextureCache = nil
        os_unfair_lock_unlock(&stateLock)
    }

    private func purgeInactiveBorderCache() {
        os_unfair_lock_lock(&stateLock)
        editTextureCache = nil
        let activeKey = makeOverlayKey(settings: renderSettings, sizeOption: Self.previewBorderOption)
        if let activeTex = overlayCache[activeKey] {
            overlayCache = [activeKey: activeTex]
            previewLRUOrder = [activeKey]
            exportLRUOrder.removeAll()
            lastReadyPreviewTexture = (renderSettings.frameStyle, renderSettings.layoutMode, activeTex)
        } else {
            overlayCache.removeAll()
            previewLRUOrder.removeAll()
            exportLRUOrder.removeAll()
            lastReadyPreviewTexture = nil
        }
        os_unfair_lock_unlock(&stateLock)
    }

    // MARK: - MTKViewDelegate (Live Preview)

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.setNeedsDisplay()
    }

    func draw(in view: MTKView) {
        os_unfair_lock_lock(&stateLock)
        let frameSet = latestFrameSet
        let settings = renderSettings
        let tick = previewTick
        os_unfair_lock_unlock(&stateLock)

        let bg = settings.frameStyle.clearColorRGB
        view.clearColor = MTLClearColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)

        let frameTex = currentPreviewOverlayTexture(for: settings)

        guard let frameSet,
              let drawable = view.currentDrawable,
              let renderPassDesc = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }

        let encoded = encodeYUVCompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: renderPassDesc,
            frameSet: frameSet,
            settings: settings,
            canvasSize: TriShotLayoutSpec.canvasSize(
                for: Self.previewBorderOption,
                frameStyle: settings.frameStyle,
                layoutMode: settings.layoutMode
            ),
            sizeOption: Self.previewBorderOption,
            filmFrameTex: frameTex,
            grainSeed: tick
        )

        if encoded {
            commandBuffer.present(drawable)
        }
        commandBuffer.commit()
    }

    // MARK: - Low-Overhead Composite Frame Render (Live Photo & 3-Frame Synchronized Video)

    /// Renders a live 3-frame composite directly into a 16-aligned BGRA `CVPixelBuffer`
    /// using zero-copy `CVMetalTextureCache` for both Live Photo and long-press movie recording.
    func renderCompositeFrame(
        frameSet: SynchronizedFrameSet,
        settings: TriShotRenderSettings,
        into destinationBuffer: CVPixelBuffer,
        grainSeed: Float,
        completion: @escaping (Bool) -> Void
    ) {
        guard let cache = textureCache else {
            completion(false)
            return
        }

        let dstWidth = CVPixelBufferGetWidth(destinationBuffer)
        let dstHeight = CVPixelBufferGetHeight(destinationBuffer)

        var dstMetalTexRef: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            destinationBuffer,
            nil,
            .bgra8Unorm,
            dstWidth,
            dstHeight,
            0,
            &dstMetalTexRef
        )

        guard status == kCVReturnSuccess,
              let validDstRef = dstMetalTexRef,
              let dstTexture = CVMetalTextureGetTexture(validDstRef),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            completion(false)
            return
        }

        let bg = settings.frameStyle.clearColorRGB
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = dstTexture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)

        let frameTex = currentPreviewOverlayTexture(for: settings)
        let encoded = encodeYUVCompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: passDesc,
            frameSet: frameSet,
            settings: settings,
            canvasSize: CGSize(width: dstWidth, height: dstHeight),
            sizeOption: Self.previewBorderOption,
            filmFrameTex: frameTex,
            grainSeed: grainSeed
        )

        guard encoded else {
            completion(false)
            return
        }

        commandBuffer.addCompletedHandler { cb in
            _ = validDstRef
            completion(cb.status == .completed)
        }
        commandBuffer.commit()
    }

    // MARK: - Action Snap Export (Multi-Frame Anti-Ghosting Denoise + Shadow Chroma Denoise + Lossless Raw Slots)

    func renderExportJPEG(
        burstFrameSet: SynchronizedBurstFrameSet,
        settings: TriShotRenderSettings,
        metadata: ExportMetadata,
        compressionQuality: CGFloat = 0.94
    ) -> ActionSnapExportResult? {
        guard let cache = textureCache else { return nil }

        let primary = burstFrameSet.primary
        let exportOption = settings.exportSize
        let frameStyle = settings.frameStyle
        let layoutMode = settings.layoutMode
        let reversed = settings.reversedSlotOrder
        let frameTex = resolveOverlayTextureSynchronously(settings: settings, sizeOption: exportOption)

        let targetSize = TriShotLayoutSpec.canvasSize(for: exportOption, frameStyle: frameStyle, layoutMode: layoutMode)
        let width = Int(targetSize.width)
        let height = Int(targetSize.height)

        guard let targetTex = makeOffscreenTargetTexture(width: width, height: height),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        var retainedCVRefs: [CVMetalTexture] = []

        // 1. Fuse Wide first (often reused by fallback slots)
        guard let wideFused = encodeTemporalFusePass(
            commandBuffer: commandBuffer,
            primary: primary.wide,
            neighbors: burstFrameSet.wideHistory,
            cache: cache,
            retainedRefs: &retainedCVRefs
        ) else {
            return nil
        }

        // 2. Fuse Tele (or reuse Wide fused texture if cropped fallback shares the same buffer)
        let teleSharesWide = (primary.tele.pixelBuffer === primary.wide.pixelBuffer)
        let teleFused: MTLTexture
        if teleSharesWide {
            teleFused = wideFused
        } else {
            guard let fused = encodeTemporalFusePass(
                commandBuffer: commandBuffer,
                primary: primary.tele,
                neighbors: burstFrameSet.teleHistory,
                cache: cache,
                retainedRefs: &retainedCVRefs
            ) else {
                return nil
            }
            teleFused = fused
        }

        // 3. Fuse UltraWide (or reuse Wide fused texture if fallback shares the same buffer)
        let ultraSharesWide = (primary.ultraWide.pixelBuffer === primary.wide.pixelBuffer)
        let ultraFused: MTLTexture
        if ultraSharesWide {
            ultraFused = wideFused
        } else {
            guard let fused = encodeTemporalFusePass(
                commandBuffer: commandBuffer,
                primary: primary.ultraWide,
                neighbors: burstFrameSet.ultraWideHistory,
                cache: cache,
                retainedRefs: &retainedCVRefs
            ) else {
                return nil
            }
            ultraFused = fused
        }

        // 4. Encode lossless upright extraction of denoised raw frames (same command buffer, zero extra GPU sync)
        let wideUprightTex = encodeUprightCopyPass(commandBuffer: commandBuffer, sourceTexture: wideFused)
        let teleUprightTex = teleSharesWide
            ? wideUprightTex
            : encodeUprightCopyPass(commandBuffer: commandBuffer, sourceTexture: teleFused)
        let ultraUprightTex = ultraSharesWide
            ? wideUprightTex
            : encodeUprightCopyPass(commandBuffer: commandBuffer, sourceTexture: ultraFused)

        // 5. Final 3-frame composite with shadow chroma bilateral denoise + film preset + border/stamps
        let passDesc = makeOffscreenRenderPass(targetTexture: targetTex, frameStyle: frameStyle)
        let seed = Float(primary.captureTime.timeIntervalSince1970.truncatingRemainder(dividingBy: 97.0))

        let slot0 = makeSlotUniform(
            slot: .tele,
            packet: primary.tele,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            enableChromaDenoise: true
        )
        let slot1 = makeSlotUniform(
            slot: .wide,
            packet: primary.wide,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            enableChromaDenoise: true
        )
        let slot2 = makeSlotUniform(
            slot: .ultraWide,
            packet: primary.ultraWide,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            enableChromaDenoise: true
        )

        let ok = encodeRGBACompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: passDesc,
            slotUniforms: (slot0, slot1, slot2),
            textures: (teleFused, wideFused, ultraFused),
            canvasSize: targetSize,
            settings: settings,
            filmFrameTex: frameTex,
            grainSeed: seed
        )
        guard ok else { return nil }

        let refsSnapshot = retainedCVRefs
        commandBuffer.addCompletedHandler { _ in
            _ = refsSnapshot
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }

        guard let exported = extractJPEGFromTexture(
            targetTex,
            width: width,
            height: height,
            compressionQuality: compressionQuality,
            metadata: metadata
        ) else {
            return nil
        }

        // Extract unfiltered, borderless upright CGImages for lossless post-capture editing
        var rawSlots: (tele: EditableSlotImage, wide: EditableSlotImage, ultraWide: EditableSlotImage)?
        if let wTex = wideUprightTex, let wCG = extractCGImageFromTexture(wTex, width: wTex.width, height: wTex.height) {
            let tCG: CGImage?
            if teleSharesWide {
                tCG = wCG
            } else if let tTex = teleUprightTex {
                tCG = extractCGImageFromTexture(tTex, width: tTex.width, height: tTex.height)
            } else {
                tCG = nil
            }

            let uCG: CGImage?
            if ultraSharesWide {
                uCG = wCG
            } else if let uTex = ultraUprightTex {
                uCG = extractCGImageFromTexture(uTex, width: uTex.width, height: uTex.height)
            } else {
                uCG = nil
            }

            if let tCG, let uCG {
                rawSlots = (
                    tele: EditableSlotImage(
                        cgImage: tCG,
                        zoomFactor: primary.tele.zoomFactor,
                        exposureGain: primary.tele.exposureGain,
                        colorBalance: primary.tele.colorBalance,
                        iso: primary.tele.iso,
                        enableChromaDenoise: true,
                        mirrorX: primary.tele.mirrorX
                    ),
                    wide: EditableSlotImage(
                        cgImage: wCG,
                        zoomFactor: primary.wide.zoomFactor,
                        exposureGain: primary.wide.exposureGain,
                        colorBalance: primary.wide.colorBalance,
                        iso: primary.wide.iso,
                        enableChromaDenoise: true,
                        mirrorX: primary.wide.mirrorX
                    ),
                    ultraWide: EditableSlotImage(
                        cgImage: uCG,
                        zoomFactor: primary.ultraWide.zoomFactor,
                        exposureGain: primary.ultraWide.exposureGain,
                        colorBalance: primary.ultraWide.colorBalance,
                        iso: primary.ultraWide.iso,
                        enableChromaDenoise: true,
                        mirrorX: primary.ultraWide.mirrorX
                    )
                )
            }
        }

        return ActionSnapExportResult(
            image: exported.image,
            jpegData: exported.jpegData,
            width: exported.width,
            height: exported.height,
            rawSlots: rawSlots
        )
    }

    // MARK: - High-Quality Sequential Still Export (Shared Metal Film Pipeline)

    func renderHighQualityExportJPEG(
        triplet: HighQualityTriplet,
        settings: TriShotRenderSettings,
        metadata: ExportMetadata,
        compressionQuality: CGFloat = 0.95
    ) -> (image: UIImage, jpegData: Data, width: Int, height: Int)? {
        let exportOption = settings.exportSize
        let frameStyle = settings.frameStyle
        let layoutMode = settings.layoutMode
        let reversed = settings.reversedSlotOrder
        let frameTex = resolveOverlayTextureSynchronously(settings: settings, sizeOption: exportOption)

        let targetSize = TriShotLayoutSpec.canvasSize(for: exportOption, frameStyle: frameStyle, layoutMode: layoutMode)
        let width = Int(targetSize.width)
        let height = Int(targetSize.height)

        guard let wideTex = makeTexture(from: triplet.wide.cgImage) else { return nil }

        let teleTex: MTLTexture
        if triplet.tele.cgImage === triplet.wide.cgImage {
            teleTex = wideTex
        } else {
            guard let tTex = makeTexture(from: triplet.tele.cgImage) else { return nil }
            teleTex = tTex
        }

        let ultraTex: MTLTexture
        if triplet.ultraWide.cgImage === triplet.wide.cgImage {
            ultraTex = wideTex
        } else {
            guard let uTex = makeTexture(from: triplet.ultraWide.cgImage) else { return nil }
            ultraTex = uTex
        }

        guard let targetTex = makeOffscreenTargetTexture(width: width, height: height),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let passDesc = makeOffscreenRenderPass(targetTexture: targetTex, frameStyle: frameStyle)
        let seed = Float(triplet.captureTime.timeIntervalSince1970.truncatingRemainder(dividingBy: 97.0))

        let slot0 = makeHighQualitySlotUniform(
            slot: .tele,
            image: triplet.tele,
            texture: teleTex,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed
        )
        let slot1 = makeHighQualitySlotUniform(
            slot: .wide,
            image: triplet.wide,
            texture: wideTex,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed
        )
        let slot2 = makeHighQualitySlotUniform(
            slot: .ultraWide,
            image: triplet.ultraWide,
            texture: ultraTex,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed
        )

        let ok = encodeRGBACompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: passDesc,
            slotUniforms: (slot0, slot1, slot2),
            textures: (teleTex, wideTex, ultraTex),
            canvasSize: targetSize,
            settings: settings,
            filmFrameTex: frameTex,
            grainSeed: seed
        )
        guard ok else { return nil }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }

        return extractJPEGFromTexture(
            targetTex,
            width: width,
            height: height,
            compressionQuality: compressionQuality,
            metadata: metadata
        )
    }

    // MARK: - Lossless Post-Capture Re-Rendering (Interactive Preview & Full-Res Export)

    private func resolveEditTextures(for source: EditableTriShotSource) -> (tele: MTLTexture, wide: MTLTexture, ultra: MTLTexture)? {
        os_unfair_lock_lock(&stateLock)
        if let cached = editTextureCache, cached.sourceID == source.id {
            os_unfair_lock_unlock(&stateLock)
            return (cached.teleTex, cached.wideTex, cached.ultraTex)
        }
        os_unfair_lock_unlock(&stateLock)

        guard let wideTex = makeTexture(from: source.wide.cgImage) else { return nil }

        let teleTex: MTLTexture
        if source.tele.cgImage === source.wide.cgImage {
            teleTex = wideTex
        } else {
            guard let t = makeTexture(from: source.tele.cgImage) else { return nil }
            teleTex = t
        }

        let ultraTex: MTLTexture
        if source.ultraWide.cgImage === source.wide.cgImage {
            ultraTex = wideTex
        } else {
            guard let u = makeTexture(from: source.ultraWide.cgImage) else { return nil }
            ultraTex = u
        }

        let entry = EditTextureCacheEntry(
            sourceID: source.id,
            teleTex: teleTex,
            wideTex: wideTex,
            ultraTex: ultraTex
        )
        os_unfair_lock_lock(&stateLock)
        editTextureCache = entry
        os_unfair_lock_unlock(&stateLock)
        return (teleTex, wideTex, ultraTex)
    }

    /// Fast lossless Metal re-render for silky interactive editing in `PhotoPreviewSheet`.
    func renderEditedPreview(
        source: EditableTriShotSource,
        editState: TriShotEditState,
        maxWidth: Int = 860
    ) -> UIImage? {
        guard let textures = resolveEditTextures(for: source) else { return nil }

        let renderSettings = editState.toRenderSettings(source: source)
        let frameStyle = editState.frameStyle
        let layoutMode = editState.layoutMode
        let reversed = editState.reversedSlotOrder
        let frameTex = resolveOverlayTextureSynchronously(settings: renderSettings, sizeOption: Self.previewBorderOption)

        let aspect = TriShotLayoutSpec.aspectRatio(
            for: Self.previewBorderOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode
        )
        let baseMaxW = (layoutMode == .horizontalTri || layoutMode == .horizontalDual) ? max(maxWidth, 1080) : maxWidth
        let width = max(240, baseMaxW)
        let height = max(240, Int((Double(width) / Double(aspect)).rounded()))
        let targetSize = CGSize(width: width, height: height)

        guard let targetTex = makeOffscreenTargetTexture(width: width, height: height),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let passDesc = makeOffscreenRenderPass(targetTexture: targetTex, frameStyle: frameStyle)
        let seed = Float(source.capturedAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 97.0))

        let slot0 = makeEditableSlotUniform(
            slot: .tele,
            image: source.tele,
            texture: textures.tele,
            sizeOption: Self.previewBorderOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.tele,
            allowChromaDenoise: false
        )
        let slot1 = makeEditableSlotUniform(
            slot: .wide,
            image: source.wide,
            texture: textures.wide,
            sizeOption: Self.previewBorderOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.wide,
            allowChromaDenoise: false
        )
        let slot2 = makeEditableSlotUniform(
            slot: .ultraWide,
            image: source.ultraWide,
            texture: textures.ultra,
            sizeOption: Self.previewBorderOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.ultraWide,
            allowChromaDenoise: false
        )

        let ok = encodeRGBACompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: passDesc,
            slotUniforms: (slot0, slot1, slot2),
            textures: (textures.tele, textures.wide, textures.ultra),
            canvasSize: targetSize,
            settings: renderSettings,
            filmFrameTex: frameTex,
            grainSeed: seed
        )
        guard ok else { return nil }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed,
              let cgImage = extractCGImageFromTexture(targetTex, width: width, height: height) else {
            return nil
        }

        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    /// Full-resolution lossless Metal export from `EditableTriShotSource`, preserving original EXIF capture date & GPS.
    func renderEditedExportJPEG(
        source: EditableTriShotSource,
        editState: TriShotEditState,
        compressionQuality: CGFloat = 0.95
    ) -> (image: UIImage, jpegData: Data, width: Int, height: Int)? {
        guard let textures = resolveEditTextures(for: source) else { return nil }

        let renderSettings = editState.toRenderSettings(source: source)
        let exportOption = editState.exportSize
        let frameStyle = editState.frameStyle
        let layoutMode = editState.layoutMode
        let reversed = editState.reversedSlotOrder
        let frameTex = resolveOverlayTextureSynchronously(settings: renderSettings, sizeOption: exportOption)

        let targetSize = TriShotLayoutSpec.canvasSize(for: exportOption, frameStyle: frameStyle, layoutMode: layoutMode)
        let width = Int(targetSize.width)
        let height = Int(targetSize.height)

        guard let targetTex = makeOffscreenTargetTexture(width: width, height: height),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let passDesc = makeOffscreenRenderPass(targetTexture: targetTex, frameStyle: frameStyle)
        let seed = Float(source.capturedAt.timeIntervalSince1970.truncatingRemainder(dividingBy: 97.0))

        let slot0 = makeEditableSlotUniform(
            slot: .tele,
            image: source.tele,
            texture: textures.tele,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.tele,
            allowChromaDenoise: true
        )
        let slot1 = makeEditableSlotUniform(
            slot: .wide,
            image: source.wide,
            texture: textures.wide,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.wide,
            allowChromaDenoise: true
        )
        let slot2 = makeEditableSlotUniform(
            slot: .ultraWide,
            image: source.ultraWide,
            texture: textures.ultra,
            sizeOption: exportOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversed,
            adjustment: editState.cropAdjustments.ultraWide,
            allowChromaDenoise: true
        )

        let ok = encodeRGBACompositePass(
            commandBuffer: commandBuffer,
            renderPassDescriptor: passDesc,
            slotUniforms: (slot0, slot1, slot2),
            textures: (textures.tele, textures.wide, textures.ultra),
            canvasSize: targetSize,
            settings: renderSettings,
            filmFrameTex: frameTex,
            grainSeed: seed
        )
        guard ok else { return nil }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }

        let metadata = ExportMetadata(
            captureDate: source.capturedAt,
            location: source.location,
            filmPreset: editState.filmPreset,
            customLUTName: editState.customLUT?.name,
            filterIntensity: editState.filterIntensity,
            frameStyle: editState.frameStyle,
            layoutMode: editState.layoutMode,
            captureMode: source.captureMode,
            focalStampText: renderSettings.focalStampText,
            livePhotoAssetIdentifier: nil
        )

        return extractJPEGFromTexture(
            targetTex,
            width: width,
            height: height,
            compressionQuality: compressionQuality,
            metadata: metadata
        )
    }

    /// Renders a lightweight ungraded ("original color") comparison JPEG matching the exact framing,
    /// layout, and border of a captured or edited photo for Darkroom's press-and-hold original comparison.
    func renderOriginalComparisonJPEG(
        source: EditableTriShotSource,
        editState: TriShotEditState,
        maxWidth: Int = 1200,
        compressionQuality: CGFloat = 0.84
    ) -> Data? {
        var ungradedState = editState
        ungradedState.filmPreset = .original
        ungradedState.customLUT = nil
        ungradedState.filterIntensity = 0.0
        ungradedState.blackMistStrength = 0.0
        ungradedState.lightLeakEnabled = false

        guard let image = renderEditedPreview(source: source, editState: ungradedState, maxWidth: maxWidth) else {
            return nil
        }
        return image.jpegData(compressionQuality: compressionQuality)
    }

    private func encodeUprightCopyPass(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture
    ) -> MTLTexture? {
        let rawIsLandscape = sourceTexture.width > sourceTexture.height
        let dstW = rawIsLandscape ? sourceTexture.height : sourceTexture.width
        let dstH = rawIsLandscape ? sourceTexture.width : sourceTexture.height

        guard let dstTex = makeOffscreenTargetTexture(width: dstW, height: dstH) else { return nil }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = dstTex
        passDesc.colorAttachments[0].loadAction = .dontCare
        passDesc.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return nil
        }

        var uniforms = UprightCopyUniformsMetal(rawIsLandscape: rawIsLandscape ? 1 : 0)
        encoder.setRenderPipelineState(uprightCopyPipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<UprightCopyUniformsMetal>.stride, index: 0)
        encoder.setFragmentTexture(sourceTexture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return dstTex
    }

    // MARK: - Temporal Fusion Pass Encoding

    private func encodeTemporalFusePass(
        commandBuffer: MTLCommandBuffer,
        primary: SlotFramePacket,
        neighbors: [RawYUVFrameSample],
        cache: CVMetalTextureCache,
        retainedRefs: inout [CVMetalTexture]
    ) -> MTLTexture? {
        guard let (y0Ref, y0Tex, uv0Ref, uv0Tex) = makeYUVTextures(from: primary.pixelBuffer, cache: cache) else {
            return nil
        }
        retainedRefs.append(y0Ref)
        retainedRefs.append(uv0Ref)

        let rawW = CVPixelBufferGetWidth(primary.pixelBuffer)
        let rawH = CVPixelBufferGetHeight(primary.pixelBuffer)

        var yTextures: [MTLTexture] = [y0Tex]
        var uvTextures: [MTLTexture] = [uv0Tex]
        var bt601Mask: UInt32 = primary.isBT601 ? 1 : 0

        for sample in neighbors.prefix(3) {
            let sW = CVPixelBufferGetWidth(sample.pixelBuffer)
            let sH = CVPixelBufferGetHeight(sample.pixelBuffer)
            guard sW == rawW, sH == rawH,
                  let (yRef, yTex, uvRef, uvTex) = makeYUVTextures(from: sample.pixelBuffer, cache: cache) else {
                continue
            }
            retainedRefs.append(yRef)
            retainedRefs.append(uvRef)
            let bitIndex = UInt32(yTextures.count)
            if sample.isBT601 {
                bt601Mask |= (1 << bitIndex)
            }
            yTextures.append(yTex)
            uvTextures.append(uvTex)
        }

        let frameCount = UInt32(yTextures.count)
        while yTextures.count < 4 {
            yTextures.append(y0Tex)
            uvTextures.append(uv0Tex)
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: rawW,
            height: rawH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private

        guard let fusedTex = device.makeTexture(descriptor: desc) else { return nil }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = fusedTex
        passDesc.colorAttachments[0].loadAction = .dontCare
        passDesc.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) else {
            return nil
        }

        var uniforms = TemporalFuseUniformsMetal(
            rawSize: SIMD2<Float>(Float(rawW), Float(rawH)),
            iso: primary.iso,
            frameCount: frameCount,
            isBT601Mask: bt601Mask
        )

        encoder.setRenderPipelineState(temporalFusePipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TemporalFuseUniformsMetal>.stride, index: 0)
        for idx in 0..<4 {
            encoder.setFragmentTexture(yTextures[idx], index: idx * 2)
            encoder.setFragmentTexture(uvTextures[idx], index: idx * 2 + 1)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        return fusedTex
    }

    // MARK: - Shared Pass Encoding

    private func encodeYUVCompositePass(
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor,
        frameSet: SynchronizedFrameSet,
        settings: TriShotRenderSettings,
        canvasSize: CGSize,
        sizeOption: ExportSizeOption,
        filmFrameTex: MTLTexture?,
        grainSeed: Float
    ) -> Bool {
        guard let cache = textureCache else { return false }

        guard let (tYRef, tY, tUVRef, tUV) = makeYUVTextures(from: frameSet.tele.pixelBuffer, cache: cache),
              let (wYRef, wY, wUVRef, wUV) = makeYUVTextures(from: frameSet.wide.pixelBuffer, cache: cache),
              let (uYRef, uY, uUVRef, uUV) = makeYUVTextures(from: frameSet.ultraWide.pixelBuffer, cache: cache) else {
            return false
        }

        let style = settings.frameStyle
        let layout = settings.layoutMode
        let reversed = settings.reversedSlotOrder
        let cachedLUT = resolveCustomLUTForPreview(settings.customLUT)
        let usingCustomLUT = (cachedLUT != nil)
        let effectiveIntensity: Float = (usingCustomLUT || settings.filmPreset != .original) ? settings.filterIntensity : 0.0
        var uniforms = TriShotUniformsMetal(
            slot0: makeSlotUniform(slot: .tele, packet: frameSet.tele, sizeOption: sizeOption, frameStyle: style, layoutMode: layout, reversedSlotOrder: reversed, enableChromaDenoise: false),
            slot1: makeSlotUniform(slot: .wide, packet: frameSet.wide, sizeOption: sizeOption, frameStyle: style, layoutMode: layout, reversedSlotOrder: reversed, enableChromaDenoise: false),
            slot2: makeSlotUniform(slot: .ultraWide, packet: frameSet.ultraWide, sizeOption: sizeOption, frameStyle: style, layoutMode: layout, reversedSlotOrder: reversed, enableChromaDenoise: false),
            canvasSize: SIMD2<Float>(Float(canvasSize.width), Float(canvasSize.height)),
            grainSeed: grainSeed,
            filmPreset: settings.filmPreset.shaderIndex,
            filmFrameEnabled: settings.needsOverlayTexture ? 1 : 0,
            hasFilmFrameTex: filmFrameTex != nil ? 1 : 0,
            filterIntensity: effectiveIntensity,
            blackMistStrength: settings.blackMistStrength,
            lightLeakEnabled: settings.lightLeakEnabled ? 1 : 0,
            lightLeakSeed: settings.lightLeakSeed,
            useCustomLUT: usingCustomLUT ? 1 : 0,
            lutSize: cachedLUT?.size ?? 2.0,
            lutDomainMin: cachedLUT.map { SIMD4<Float>($0.domainMin.x, $0.domainMin.y, $0.domainMin.z, 0) } ?? SIMD4<Float>(0, 0, 0, 0),
            lutDomainMax: cachedLUT.map { SIMD4<Float>($0.domainMax.x, $0.domainMax.y, $0.domainMax.z, 0) } ?? SIMD4<Float>(1, 1, 1, 0)
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return false
        }

        encoder.setRenderPipelineState(yuvPipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TriShotUniformsMetal>.stride, index: 0)
        encoder.setFragmentTexture(tY, index: 0)
        encoder.setFragmentTexture(tUV, index: 1)
        encoder.setFragmentTexture(wY, index: 2)
        encoder.setFragmentTexture(wUV, index: 3)
        encoder.setFragmentTexture(uY, index: 4)
        encoder.setFragmentTexture(uUV, index: 5)
        encoder.setFragmentTexture(filmFrameTex ?? wY, index: 6)
        encoder.setFragmentTexture(cachedLUT?.texture ?? fallbackLUT3DTexture, index: 7)

        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        commandBuffer.addCompletedHandler { _ in
            _ = (tYRef, tUVRef, wYRef, wUVRef, uYRef, uUVRef)
        }

        return true
    }

    private func encodeRGBACompositePass(
        commandBuffer: MTLCommandBuffer,
        renderPassDescriptor: MTLRenderPassDescriptor,
        slotUniforms: (SlotUniformsMetal, SlotUniformsMetal, SlotUniformsMetal),
        textures: (MTLTexture, MTLTexture, MTLTexture),
        canvasSize: CGSize,
        settings: TriShotRenderSettings,
        filmFrameTex: MTLTexture?,
        grainSeed: Float
    ) -> Bool {
        let cachedLUT = resolveCustomLUTSynchronously(settings.customLUT)
        let usingCustomLUT = (cachedLUT != nil)
        let effectiveIntensity: Float = (usingCustomLUT || settings.filmPreset != .original) ? settings.filterIntensity : 0.0
        var uniforms = TriShotUniformsMetal(
            slot0: slotUniforms.0,
            slot1: slotUniforms.1,
            slot2: slotUniforms.2,
            canvasSize: SIMD2<Float>(Float(canvasSize.width), Float(canvasSize.height)),
            grainSeed: grainSeed,
            filmPreset: settings.filmPreset.shaderIndex,
            filmFrameEnabled: settings.needsOverlayTexture ? 1 : 0,
            hasFilmFrameTex: filmFrameTex != nil ? 1 : 0,
            filterIntensity: effectiveIntensity,
            blackMistStrength: settings.blackMistStrength,
            lightLeakEnabled: settings.lightLeakEnabled ? 1 : 0,
            lightLeakSeed: settings.lightLeakSeed,
            useCustomLUT: usingCustomLUT ? 1 : 0,
            lutSize: cachedLUT?.size ?? 2.0,
            lutDomainMin: cachedLUT.map { SIMD4<Float>($0.domainMin.x, $0.domainMin.y, $0.domainMin.z, 0) } ?? SIMD4<Float>(0, 0, 0, 0),
            lutDomainMax: cachedLUT.map { SIMD4<Float>($0.domainMax.x, $0.domainMax.y, $0.domainMax.z, 0) } ?? SIMD4<Float>(1, 1, 1, 0)
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            return false
        }

        encoder.setRenderPipelineState(rgbaPipelineState)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TriShotUniformsMetal>.stride, index: 0)
        encoder.setFragmentTexture(textures.0, index: 0)
        encoder.setFragmentTexture(textures.1, index: 1)
        encoder.setFragmentTexture(textures.2, index: 2)
        encoder.setFragmentTexture(filmFrameTex ?? textures.1, index: 3)
        encoder.setFragmentTexture(cachedLUT?.texture ?? fallbackLUT3DTexture, index: 4)

        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        return true
    }

    // MARK: - Uniform & Texture Helpers

    private func makeSlotUniform(
        slot: LensSlot,
        packet: SlotFramePacket,
        sizeOption: ExportSizeOption,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        reversedSlotOrder: Bool,
        enableChromaDenoise: Bool,
        adjustment: SlotCropAdjustment = .identity
    ) -> SlotUniformsMetal {
        let r = TriShotLayoutSpec.normalizedWindowRect(
            for: slot,
            option: sizeOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversedSlotOrder
        )
        let rawW = CVPixelBufferGetWidth(packet.pixelBuffer)
        let rawH = CVPixelBufferGetHeight(packet.pixelBuffer)
        return SlotUniformsMetal(
            windowRect: SIMD4<Float>(Float(r.origin.x), Float(r.origin.y), Float(r.size.width), Float(r.size.height)),
            colorBalance: SIMD4<Float>(packet.colorBalance.x, packet.colorBalance.y, packet.colorBalance.z, 1.0),
            rawSize: SIMD2<Float>(Float(rawW), Float(rawH)),
            cropOffset: SIMD2<Float>(adjustment.offsetX, adjustment.offsetY),
            zoomFactor: packet.zoomFactor,
            extraZoom: max(SlotCropAdjustment.minZoom, min(SlotCropAdjustment.maxZoom, adjustment.extraZoom)),
            exposureGain: packet.exposureGain,
            iso: packet.iso,
            isBT601: packet.isBT601 ? 1 : 0,
            rawIsLandscape: rawW > rawH ? 1 : 0,
            enableChromaDenoise: enableChromaDenoise ? 1 : 0,
            mirrorX: packet.mirrorX ? 1 : 0
        )
    }

    private func makeHighQualitySlotUniform(
        slot: LensSlot,
        image: HighQualitySlotImage,
        texture: MTLTexture,
        sizeOption: ExportSizeOption,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        reversedSlotOrder: Bool,
        adjustment: SlotCropAdjustment = .identity
    ) -> SlotUniformsMetal {
        let r = TriShotLayoutSpec.normalizedWindowRect(
            for: slot,
            option: sizeOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversedSlotOrder
        )
        return SlotUniformsMetal(
            windowRect: SIMD4<Float>(Float(r.origin.x), Float(r.origin.y), Float(r.size.width), Float(r.size.height)),
            colorBalance: SIMD4<Float>(image.colorBalance.x, image.colorBalance.y, image.colorBalance.z, 1.0),
            rawSize: SIMD2<Float>(Float(texture.width), Float(texture.height)),
            cropOffset: SIMD2<Float>(adjustment.offsetX, adjustment.offsetY),
            zoomFactor: image.zoomFactor,
            extraZoom: max(SlotCropAdjustment.minZoom, min(SlotCropAdjustment.maxZoom, adjustment.extraZoom)),
            exposureGain: image.exposureGain,
            iso: max(50.0, image.iso * 0.45),
            isBT601: 0,
            rawIsLandscape: 0,
            enableChromaDenoise: image.iso > 450.0 ? 1 : 0,
            mirrorX: 0
        )
    }

    private func makeEditableSlotUniform(
        slot: LensSlot,
        image: EditableSlotImage,
        texture: MTLTexture,
        sizeOption: ExportSizeOption,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        reversedSlotOrder: Bool,
        adjustment: SlotCropAdjustment,
        allowChromaDenoise: Bool
    ) -> SlotUniformsMetal {
        let r = TriShotLayoutSpec.normalizedWindowRect(
            for: slot,
            option: sizeOption,
            frameStyle: frameStyle,
            layoutMode: layoutMode,
            reversedSlotOrder: reversedSlotOrder
        )
        return SlotUniformsMetal(
            windowRect: SIMD4<Float>(Float(r.origin.x), Float(r.origin.y), Float(r.size.width), Float(r.size.height)),
            colorBalance: SIMD4<Float>(image.colorBalance.x, image.colorBalance.y, image.colorBalance.z, 1.0),
            rawSize: SIMD2<Float>(Float(texture.width), Float(texture.height)),
            cropOffset: SIMD2<Float>(adjustment.offsetX, adjustment.offsetY),
            zoomFactor: image.zoomFactor,
            extraZoom: max(SlotCropAdjustment.minZoom, min(SlotCropAdjustment.maxZoom, adjustment.extraZoom)),
            exposureGain: image.exposureGain,
            iso: image.iso,
            isBT601: 0,
            rawIsLandscape: 0,
            enableChromaDenoise: (allowChromaDenoise && image.enableChromaDenoise) ? 1 : 0,
            mirrorX: image.mirrorX ? 1 : 0
        )
    }

    private func makeOffscreenTargetTexture(width: Int, height: Int) -> MTLTexture? {
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = .shared
        return device.makeTexture(descriptor: texDesc)
    }

    private func makeOffscreenRenderPass(targetTexture: MTLTexture, frameStyle: FrameStyle) -> MTLRenderPassDescriptor {
        let bg = frameStyle.clearColorRGB
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = targetTexture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
        return passDesc
    }

    private func makeTexture(from cgImage: CGImage) -> MTLTexture? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        )

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let rawPtr = ctx.data else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: rawPtr,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    private func extractCGImageFromTexture(
        _ targetTex: MTLTexture,
        width: Int,
        height: Int
    ) -> CGImage? {
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        var rawBytes = Data(count: byteCount)
        rawBytes.withUnsafeMutableBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            targetTex.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        guard let provider = CGDataProvider(data: rawBytes as CFData) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        )

        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private func extractJPEGFromTexture(
        _ targetTex: MTLTexture,
        width: Int,
        height: Int,
        compressionQuality: CGFloat,
        metadata: ExportMetadata
    ) -> (image: UIImage, jpegData: Data, width: Int, height: Int)? {
        guard let cgImage = extractCGImageFromTexture(targetTex, width: width, height: height) else {
            return nil
        }

        let uiImage = UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        guard let jpeg = encodeJPEG(
            cgImage: cgImage,
            compressionQuality: compressionQuality,
            metadata: metadata
        ) else {
            return nil
        }
        return (uiImage, jpeg, width, height)
    }

    /// Encodes JPEG with complete EXIF, TIFF, GPS, and optional Live Photo MakerApple["17"] metadata.
    private func encodeJPEG(
        cgImage: CGImage,
        compressionQuality: CGFloat,
        metadata: ExportMetadata
    ) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let localFormatter = DateFormatter()
        localFormatter.locale = Locale(identifier: "en_US_POSIX")
        localFormatter.calendar = Calendar(identifier: .gregorian)
        localFormatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let dateTimeString = localFormatter.string(from: metadata.captureDate)

        let tzSeconds = TimeZone.current.secondsFromGMT(for: metadata.captureDate)
        let tzSign = tzSeconds >= 0 ? "+" : "-"
        let tzAbs = abs(tzSeconds)
        let offsetString = String(format: "%@%02d:%02d", tzSign, tzAbs / 3600, (tzAbs % 3600) / 60)

        let intensityPct = Int(round(metadata.filterIntensity * 100.0))
        let comment = "TriShot 2.0 | \(metadata.layoutMode.shortTitle) | \(metadata.captureMode.shortTitle) | \(metadata.effectiveFilmStockBadge) \(intensityPct)% | \(metadata.frameStyle.shortTitle) | \(metadata.focalStampText)"

        let exifDict: [CFString: Any] = [
            kCGImagePropertyExifDateTimeOriginal: dateTimeString,
            kCGImagePropertyExifDateTimeDigitized: dateTimeString,
            kCGImagePropertyExifOffsetTimeOriginal: offsetString,
            kCGImagePropertyExifOffsetTimeDigitized: offsetString,
            kCGImagePropertyExifUserComment: comment
        ]

        let tiffDict: [CFString: Any] = [
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: Self.hardwareModelName(),
            kCGImagePropertyTIFFSoftware: "TriShot 2.0",
            kCGImagePropertyTIFFDateTime: dateTimeString
        ]

        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality,
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyExifDictionary: exifDict,
            kCGImagePropertyTIFFDictionary: tiffDict
        ]

        if let location = metadata.location {
            let utcTimeFmt = DateFormatter()
            utcTimeFmt.locale = Locale(identifier: "en_US_POSIX")
            utcTimeFmt.calendar = Calendar(identifier: .gregorian)
            utcTimeFmt.timeZone = TimeZone(secondsFromGMT: 0)
            utcTimeFmt.dateFormat = "HH:mm:ss.SS"

            let utcDateFmt = DateFormatter()
            utcDateFmt.locale = Locale(identifier: "en_US_POSIX")
            utcDateFmt.calendar = Calendar(identifier: .gregorian)
            utcDateFmt.timeZone = TimeZone(secondsFromGMT: 0)
            utcDateFmt.dateFormat = "yyyy:MM:dd"

            let coord = location.coordinate
            let gpsDict: [CFString: Any] = [
                kCGImagePropertyGPSLatitude: abs(coord.latitude),
                kCGImagePropertyGPSLatitudeRef: coord.latitude >= 0 ? "N" : "S",
                kCGImagePropertyGPSLongitude: abs(coord.longitude),
                kCGImagePropertyGPSLongitudeRef: coord.longitude >= 0 ? "E" : "W",
                kCGImagePropertyGPSAltitude: abs(location.altitude),
                kCGImagePropertyGPSAltitudeRef: location.altitude >= 0 ? 0 : 1,
                kCGImagePropertyGPSTimeStamp: utcTimeFmt.string(from: location.timestamp),
                kCGImagePropertyGPSDateStamp: utcDateFmt.string(from: location.timestamp)
            ]
            properties[kCGImagePropertyGPSDictionary] = gpsDict
        }

        if let assetID = metadata.livePhotoAssetIdentifier {
            properties[kCGImagePropertyMakerAppleDictionary] = [
                "17": assetID
            ]
        }

        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func hardwareModelName() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { acc, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            acc.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? "iPhone" : identifier
    }

    private func makeYUVTextures(
        from pixelBuffer: CVPixelBuffer,
        cache: CVMetalTextureCache
    ) -> (CVMetalTexture, MTLTexture, CVMetalTexture, MTLTexture)? {
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        var yRef: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .r8Unorm,
            yWidth,
            yHeight,
            0,
            &yRef
        )
        guard yStatus == kCVReturnSuccess,
              let validYRef = yRef,
              let yTex = CVMetalTextureGetTexture(validYRef) else {
            return nil
        }

        let uvWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        var uvRef: CVMetalTexture?
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            .rg8Unorm,
            uvWidth,
            uvHeight,
            1,
            &uvRef
        )
        guard uvStatus == kCVReturnSuccess,
              let validUVRef = uvRef,
              let uvTex = CVMetalTextureGetTexture(validUVRef) else {
            return nil
        }

        return (validYRef, yTex, validUVRef, uvTex)
    }
}
