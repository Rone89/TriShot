import Foundation
import CoreGraphics
import UIKit
import Metal

/// Procedurally renders 100% original resolution-adaptive border, stamp, city, and cinema-subtitle
/// overlay textures for all 4 `LayoutMode`s × 5 `FrameStyle`s.
enum TriShotFilmFrameGenerator {
    private struct BorderTypography {
        let stockBadge: String
        let primaryStamp: String
        let secondaryStamp: String
        let lowerStamp: String
        let rightStamp: String
        let footerStamp: String

        init(preset: FilmPreset, customLUTName: String?) {
            if let customLUTName, !customLUTName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let badge = CustomLUTSelection.makeBorderBadge(from: customLUTName)
                self.stockBadge = badge
                self.primaryStamp = "TRISHOT \(badge)"
                self.secondaryStamp = badge
                self.lowerStamp = "\(badge)-3"
                self.rightStamp = "3D LUT CUBE FILM"
                self.footerStamp = "TRISHOT  ·  \(badge)  ·  TRI-SYNC"
            } else {
                self.stockBadge = preset.stockBadge
                self.primaryStamp = preset.borderPrimaryStamp
                self.secondaryStamp = preset.borderSecondaryStamp
                self.lowerStamp = preset.borderLowerStamp
                self.rightStamp = preset.borderRightStamp
                self.footerStamp = preset.borderFooterStamp
            }
        }
    }

    static func generateTexture(
        device: MTLDevice,
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        preset: FilmPreset,
        customLUTName: String? = nil,
        dateStampText: String?,
        locationFocalStampText: String?,
        cinemaSubtitle: String?,
        sizeOption: ExportSizeOption = .standard
    ) -> MTLTexture? {
        let typography = BorderTypography(preset: preset, customLUTName: customLUTName)
        let trimmedSubtitle = cinemaSubtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeSubtitle = (trimmedSubtitle?.isEmpty == false) ? trimmedSubtitle : nil

        // Minimal split without any active stamps or subtitle needs no overlay texture at all
        if frameStyle == .minimalSplit &&
           dateStampText == nil &&
           locationFocalStampText == nil &&
           activeSubtitle == nil {
            return nil
        }

        let geom = TriShotLayoutSpec.geometry(for: sizeOption, frameStyle: frameStyle, layoutMode: layoutMode)
        let width = geom.width
        let height = geom.height
        let scale = TriShotLayoutSpec.typographyScale(for: sizeOption, layoutMode: layoutMode)
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        // Top-left coordinate system matching Metal UV (0, 0) = Top-Left directly
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let windows = geom.windows

        switch frameStyle {
        case .classicFilm:
            renderClassicFilm(
                in: ctx,
                fullRect: fullRect,
                windows: windows,
                marginX: geom.marginX,
                layoutMode: layoutMode,
                scale: scale,
                colorSpace: colorSpace,
                typography: typography,
                dateStampText: dateStampText,
                footerMetaText: locationFocalStampText,
                subtitle: activeSubtitle
            )

        case .galleryWhite:
            renderGalleryWhite(
                in: ctx,
                fullRect: fullRect,
                windows: windows,
                layoutMode: layoutMode,
                scale: scale,
                typography: typography,
                dateStampText: dateStampText,
                footerMetaText: locationFocalStampText,
                subtitle: activeSubtitle
            )

        case .cinemaWide:
            renderCinemaWide(
                in: ctx,
                fullRect: fullRect,
                windows: windows,
                layoutMode: layoutMode,
                scale: scale,
                typography: typography,
                dateStampText: dateStampText,
                footerMetaText: locationFocalStampText,
                subtitle: activeSubtitle
            )

        case .polaroidStrip:
            renderPolaroidStrip(
                in: ctx,
                fullRect: fullRect,
                windows: windows,
                layoutMode: layoutMode,
                scale: scale,
                typography: typography,
                dateStampText: dateStampText,
                footerMetaText: locationFocalStampText,
                subtitle: activeSubtitle
            )

        case .minimalSplit:
            renderMinimalSplitStamps(
                in: ctx,
                fullRect: fullRect,
                windows: windows,
                layoutMode: layoutMode,
                scale: scale,
                dateStampText: dateStampText,
                footerMetaText: locationFocalStampText,
                subtitle: activeSubtitle
            )
        }

        guard let dataPtr = ctx.data else { return nil }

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
            withBytes: dataPtr,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    // MARK: - 1. Classic Matte Black Film Frame

    private static func renderClassicFilm(
        in ctx: CGContext,
        fullRect: CGRect,
        windows: [CGRect],
        marginX: CGFloat,
        layoutMode: LayoutMode,
        scale: CGFloat,
        colorSpace: CGColorSpace,
        typography: BorderTypography,
        dateStampText: String?,
        footerMetaText: String?,
        subtitle: String?
    ) {
        ctx.setFillColor(red: 0.075, green: 0.074, blue: 0.078, alpha: 1.0)
        ctx.fill(fullRect)

        drawSubtleSpeckles(
            in: ctx,
            fullRect: fullRect,
            scale: scale,
            color: (0.14, 0.135, 0.13, 0.14),
            count: 420,
            seedValue: 0x54524953484F54
        )

        for rect in windows {
            cutoutWindow(in: ctx, rect: rect, cornerRadius: 5.0 * scale)
            drawInnerGateVignette(in: ctx, rect: rect, scale: scale, colorSpace: colorSpace)
        }

        UIGraphicsPushContext(ctx)
        drawAmberEdgeMarkings(
            in: ctx,
            windows: windows,
            canvasSize: fullRect.size,
            marginX: marginX,
            layoutMode: layoutMode,
            scale: scale,
            typography: typography,
            footerMetaText: footerMetaText
        )
        if let dateStampText, let dateTarget = dateStampTargetWindow(windows: windows, layoutMode: layoutMode) {
            drawQuartzDateStamp(in: ctx, text: dateStampText, windowRect: dateTarget, scale: scale)
        }
        if let subtitle {
            drawCinemaSubtitle(
                in: ctx,
                text: subtitle,
                fullRect: fullRect,
                windows: windows,
                frameStyle: .classicFilm,
                layoutMode: layoutMode,
                hasDateStamp: dateStampText != nil,
                scale: scale
            )
        }
        UIGraphicsPopContext()
    }

    // MARK: - 2. Gallery Museum White Frame (#F6F4EF)

    private static func renderGalleryWhite(
        in ctx: CGContext,
        fullRect: CGRect,
        windows: [CGRect],
        layoutMode: LayoutMode,
        scale: CGFloat,
        typography: BorderTypography,
        dateStampText: String?,
        footerMetaText: String?,
        subtitle: String?
    ) {
        ctx.setFillColor(red: 0.965, green: 0.957, blue: 0.937, alpha: 1.0)
        ctx.fill(fullRect)

        drawSubtleSpeckles(
            in: ctx,
            fullRect: fullRect,
            scale: scale,
            color: (0.86, 0.84, 0.80, 0.14),
            count: 340,
            seedValue: 0x47414C4C455259
        )

        for rect in windows {
            cutoutWindow(in: ctx, rect: rect, cornerRadius: 2.0 * scale)

            ctx.saveGState()
            let strokeRect = rect.insetBy(dx: -1.0 * scale, dy: -1.0 * scale)
            let path = UIBezierPath(roundedRect: strokeRect, cornerRadius: 2.0 * scale).cgPath
            ctx.setStrokeColor(red: 0.78, green: 0.76, blue: 0.73, alpha: 0.85)
            ctx.setLineWidth(2.0 * scale)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
        }

        UIGraphicsPushContext(ctx)
        let contentMaxY = windows.map(\.maxY).max() ?? (fullRect.height * 0.9)
        let footerCenterY = contentMaxY + (fullRect.height - contentMaxY) * 0.50

        let primaryColor = UIColor(red: 0.30, green: 0.29, blue: 0.27, alpha: 0.88)
        let secondaryColor = UIColor(red: 0.48, green: 0.46, blue: 0.43, alpha: 0.85)
        let titleFont = UIFont.monospacedSystemFont(ofSize: 21.0 * scale, weight: .semibold)
        let subFont = UIFont.monospacedSystemFont(ofSize: 18.0 * scale, weight: .regular)

        if let meta = footerMetaText {
            drawCenteredText(
                "TRISHOT  ·  \(typography.stockBadge)",
                at: CGPoint(x: fullRect.midX, y: footerCenterY - 19.0 * scale),
                font: titleFont,
                color: primaryColor,
                kern: 4.0 * scale
            )
            drawCenteredText(
                meta,
                at: CGPoint(x: fullRect.midX, y: footerCenterY + 19.0 * scale),
                font: subFont,
                color: secondaryColor,
                kern: 2.8 * scale
            )
        } else {
            drawCenteredText(
                "TRISHOT  ·  \(typography.stockBadge)",
                at: CGPoint(x: fullRect.midX, y: footerCenterY),
                font: titleFont,
                color: primaryColor,
                kern: 4.5 * scale
            )
        }

        if let dateStampText, let dateTarget = dateStampTargetWindow(windows: windows, layoutMode: layoutMode) {
            drawQuartzDateStamp(in: ctx, text: dateStampText, windowRect: dateTarget, scale: scale)
        }
        if let subtitle {
            drawCinemaSubtitle(
                in: ctx,
                text: subtitle,
                fullRect: fullRect,
                windows: windows,
                frameStyle: .galleryWhite,
                layoutMode: layoutMode,
                hasDateStamp: dateStampText != nil,
                scale: scale
            )
        }
        UIGraphicsPopContext()
    }

    // MARK: - 3. Cinema Wide 2.35:1 Letterbox Frame

    private static func renderCinemaWide(
        in ctx: CGContext,
        fullRect: CGRect,
        windows: [CGRect],
        layoutMode: LayoutMode,
        scale: CGFloat,
        typography: BorderTypography,
        dateStampText: String?,
        footerMetaText: String?,
        subtitle: String?
    ) {
        ctx.setFillColor(red: 0.020, green: 0.020, blue: 0.024, alpha: 1.0)
        ctx.fill(fullRect)

        for rect in windows {
            cutoutWindow(in: ctx, rect: rect, cornerRadius: 2.0 * scale)

            ctx.saveGState()
            let strokeRect = rect.insetBy(dx: -0.75 * scale, dy: -0.75 * scale)
            let path = UIBezierPath(roundedRect: strokeRect, cornerRadius: 2.0 * scale).cgPath
            ctx.setStrokeColor(red: 0.90, green: 0.87, blue: 0.82, alpha: 0.14)
            ctx.setLineWidth(1.5 * scale)
            ctx.addPath(path)
            ctx.strokePath()
            ctx.restoreGState()
        }

        UIGraphicsPushContext(ctx)
        let contentMinY = windows.map(\.minY).min() ?? 200.0
        let contentMaxY = windows.map(\.maxY).max() ?? (fullRect.height - 300.0)

        let topBarCenterY = contentMinY * 0.54
        let topFont = UIFont.monospacedSystemFont(ofSize: 18.0 * scale, weight: .medium)
        let subtleSilver = UIColor(red: 0.78, green: 0.75, blue: 0.70, alpha: 0.45)
        let headerLabel: String = {
            switch layoutMode {
            case .singleFrame:
                return "2.35 : 1  ·  ANAMORPHIC SINGLE"
            case .verticalDual, .horizontalDual:
                return "2.35 : 1  ·  ANAMORPHIC DUAL-SYNC"
            case .dualFrontBack:
                return "CINEMA DUAL  ·  REAR & FRONT"
            case .verticalTri, .horizontalTri, .magazineSplit:
                return "2.35 : 1  ·  ANAMORPHIC TRI-SYNC"
            }
        }()
        drawCenteredText(
            headerLabel,
            at: CGPoint(x: fullRect.midX, y: topBarCenterY),
            font: topFont,
            color: subtleSilver,
            kern: 5.5 * scale
        )

        let bottomBandHeight = fullRect.height - contentMaxY
        let hasSubtitle = (subtitle != nil)
        // If cinema subtitle is present, place subtitle cleanly in upper portion of bottom letterbox bar
        // and nest credits neatly beneath it so both breathe effortlessly.
        let creditsCenterY = hasSubtitle
            ? (contentMaxY + bottomBandHeight * 0.72)
            : (contentMaxY + bottomBandHeight * 0.48)

        let mainColor = UIColor(red: 0.88, green: 0.84, blue: 0.76, alpha: 0.88)
        let accentColor = UIColor(red: 0.86, green: 0.62, blue: 0.34, alpha: 0.80)
        let mainFont = UIFont.monospacedSystemFont(ofSize: (hasSubtitle ? 19.0 : 22.0) * scale, weight: .semibold)
        let metaFont = UIFont.monospacedSystemFont(ofSize: (hasSubtitle ? 16.5 : 19.0) * scale, weight: .regular)

        if let meta = footerMetaText {
            let lineGap: CGFloat = (hasSubtitle ? 17.0 : 23.0) * scale
            drawCenteredText(
                "TRISHOT CINEMA  ·  \(typography.stockBadge)",
                at: CGPoint(x: fullRect.midX, y: creditsCenterY - lineGap),
                font: mainFont,
                color: mainColor,
                kern: 4.5 * scale
            )
            drawCenteredText(
                meta,
                at: CGPoint(x: fullRect.midX, y: creditsCenterY + lineGap),
                font: metaFont,
                color: accentColor,
                kern: 3.5 * scale
            )
        } else {
            drawCenteredText(
                "TRISHOT CINEMA  ·  \(typography.stockBadge)",
                at: CGPoint(x: fullRect.midX, y: creditsCenterY),
                font: mainFont,
                color: mainColor,
                kern: 5.0 * scale
            )
        }

        if let dateStampText, let dateTarget = dateStampTargetWindow(windows: windows, layoutMode: layoutMode) {
            drawQuartzDateStamp(in: ctx, text: dateStampText, windowRect: dateTarget, scale: scale)
        }
        if let subtitle {
            drawCinemaSubtitle(
                in: ctx,
                text: subtitle,
                fullRect: fullRect,
                windows: windows,
                frameStyle: .cinemaWide,
                layoutMode: layoutMode,
                hasDateStamp: dateStampText != nil,
                scale: scale
            )
        }
        UIGraphicsPopContext()
    }

    // MARK: - 4. Vintage Polaroid Strip Frame

    private static func renderPolaroidStrip(
        in ctx: CGContext,
        fullRect: CGRect,
        windows: [CGRect],
        layoutMode: LayoutMode,
        scale: CGFloat,
        typography: BorderTypography,
        dateStampText: String?,
        footerMetaText: String?,
        subtitle: String?
    ) {
        ctx.setFillColor(red: 0.957, green: 0.945, blue: 0.918, alpha: 1.0)
        ctx.fill(fullRect)

        drawSubtleSpeckles(
            in: ctx,
            fullRect: fullRect,
            scale: scale,
            color: (0.82, 0.79, 0.74, 0.16),
            count: 420,
            seedValue: 0x504F4C41524F4944
        )

        for rect in windows {
            cutoutWindow(in: ctx, rect: rect, cornerRadius: 2.0 * scale)

            ctx.saveGState()
            let insetPath = UIBezierPath(rect: rect).cgPath
            ctx.addPath(insetPath)
            ctx.clip()

            ctx.setStrokeColor(red: 0.16, green: 0.15, blue: 0.14, alpha: 0.22)
            ctx.setLineWidth(5.0 * scale)
            ctx.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            ctx.strokePath()

            ctx.setStrokeColor(red: 0.65, green: 0.62, blue: 0.58, alpha: 0.35)
            ctx.setLineWidth(2.0 * scale)
            ctx.stroke(rect)
            ctx.restoreGState()
        }

        UIGraphicsPushContext(ctx)
        let chinTop = windows.map(\.maxY).max() ?? (fullRect.height * 0.85)
        let chinHeight = fullRect.height - chinTop
        let chinCenterY = chinTop + chinHeight * 0.50

        let inkDark = UIColor(red: 0.19, green: 0.18, blue: 0.16, alpha: 0.88)
        let inkMuted = UIColor(red: 0.42, green: 0.40, blue: 0.37, alpha: 0.85)
        let inkWarm = UIColor(red: 0.74, green: 0.38, blue: 0.16, alpha: 0.88)

        let primaryFont = UIFont(name: "CourierNewPS-BoldMT", size: 30.0 * scale)
            ?? UIFont.monospacedSystemFont(ofSize: 28.0 * scale, weight: .bold)
        let secondaryFont = UIFont(name: "CourierNewPSMT", size: 22.0 * scale)
            ?? UIFont.monospacedSystemFont(ofSize: 21.0 * scale, weight: .medium)
        let dateFont = UIFont(name: "CourierNewPS-BoldMT", size: 21.0 * scale)
            ?? UIFont.monospacedSystemFont(ofSize: 20.0 * scale, weight: .semibold)

        ctx.saveGState()
        ctx.setFillColor(UIColor(red: 0.78, green: 0.75, blue: 0.70, alpha: 0.65).cgColor)
        let ruleW = 140.0 * scale
        ctx.fill(CGRect(x: fullRect.midX - ruleW / 2.0, y: chinTop + chinHeight * 0.22, width: ruleW, height: 2.0 * scale))
        ctx.restoreGState()

        let hasSubline = (footerMetaText != nil || dateStampText != nil)
        drawCenteredText(
            "TRISHOT  ·  \(typography.stockBadge)",
            at: CGPoint(x: fullRect.midX, y: hasSubline ? chinCenterY - 22.0 * scale : chinCenterY),
            font: primaryFont,
            color: inkDark,
            kern: 4.2 * scale
        )

        if let meta = footerMetaText, let date = dateStampText {
            drawCenteredText(
                "\(meta)   /   \(date)",
                at: CGPoint(x: fullRect.midX, y: chinCenterY + 32.0 * scale),
                font: secondaryFont,
                color: inkMuted,
                kern: 2.4 * scale
            )
        } else if let meta = footerMetaText {
            drawCenteredText(
                meta,
                at: CGPoint(x: fullRect.midX, y: chinCenterY + 32.0 * scale),
                font: secondaryFont,
                color: inkMuted,
                kern: 2.8 * scale
            )
        } else if let date = dateStampText {
            drawCenteredText(
                date,
                at: CGPoint(x: fullRect.midX, y: chinCenterY + 32.0 * scale),
                font: dateFont,
                color: inkWarm,
                kern: 3.6 * scale
            )
        }

        if let subtitle {
            drawCinemaSubtitle(
                in: ctx,
                text: subtitle,
                fullRect: fullRect,
                windows: windows,
                frameStyle: .polaroidStrip,
                layoutMode: layoutMode,
                hasDateStamp: false,
                scale: scale
            )
        }
        UIGraphicsPopContext()
    }

    // MARK: - 5. Minimal Split Optional Corner Stamps & Subtitle

    private static func renderMinimalSplitStamps(
        in ctx: CGContext,
        fullRect: CGRect,
        windows: [CGRect],
        layoutMode: LayoutMode,
        scale: CGFloat,
        dateStampText: String?,
        footerMetaText: String?,
        subtitle: String?
    ) {
        UIGraphicsPushContext(ctx)
        if let dateStampText, let dateTarget = dateStampTargetWindow(windows: windows, layoutMode: layoutMode) {
            drawQuartzDateStamp(in: ctx, text: dateStampText, windowRect: dateTarget, scale: scale)
        }

        if let meta = footerMetaText {
            let bottomLeftWindow: CGRect = {
                switch layoutMode {
                case .horizontalTri, .horizontalDual:
                    return windows.first ?? fullRect
                case .magazineSplit:
                    return windows.count >= 2 ? windows[1] : (windows.last ?? fullRect)
                default:
                    return windows.last ?? fullRect
                }
            }()

            ctx.saveGState()
            let font = UIFont.monospacedSystemFont(ofSize: 21.0 * scale, weight: .semibold)
            let textColor = UIColor(white: 1.0, alpha: 0.78)
            let shadowColor = UIColor(white: 0.0, alpha: 0.76)
            ctx.setShadow(offset: CGSize(width: 0, height: 1.5 * scale), blur: 6.0 * scale, color: shadowColor.cgColor)

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor,
                .kern: 1.8 * scale
            ]
            let attrStr = NSAttributedString(string: meta, attributes: attrs)
            let size = attrStr.size()
            let origin = CGPoint(
                x: bottomLeftWindow.minX + 32.0 * scale,
                y: bottomLeftWindow.maxY - size.height - 26.0 * scale
            )
            attrStr.draw(at: origin)
            ctx.restoreGState()
        }

        if let subtitle {
            drawCinemaSubtitle(
                in: ctx,
                text: subtitle,
                fullRect: fullRect,
                windows: windows,
                frameStyle: .minimalSplit,
                layoutMode: layoutMode,
                hasDateStamp: dateStampText != nil || footerMetaText != nil,
                scale: scale
            )
        }
        UIGraphicsPopContext()
    }

    // MARK: - Classic Cinema Warm-Yellow Subtitle Bar

    private static func drawCinemaSubtitle(
        in ctx: CGContext,
        text: String,
        fullRect: CGRect,
        windows: [CGRect],
        frameStyle: FrameStyle,
        layoutMode: LayoutMode,
        hasDateStamp: Bool,
        scale: CGFloat
    ) {
        let contentMaxY = windows.map(\.maxY).max() ?? fullRect.height
        let fontSize: CGFloat = ((layoutMode == .horizontalTri || layoutMode == .horizontalDual) ? 46.0 : 42.0) * scale
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)

        let warmYellow = UIColor(red: 1.00, green: 0.91, blue: 0.58, alpha: 0.97)
        let darkStroke = UIColor(red: 0.04, green: 0.03, blue: 0.02, alpha: 0.88)
        let dropShadow = UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.82)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: warmYellow,
            .strokeColor: darkStroke,
            .strokeWidth: -3.2,
            .kern: 2.2 * scale,
            .paragraphStyle: paragraph
        ]

        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let maxTextWidth = fullRect.width - 140.0 * scale
        let bounding = attrStr.boundingRect(
            with: CGSize(width: maxTextWidth, height: fontSize * 2.2),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let drawWidth = min(maxTextWidth, ceil(bounding.width) + 12.0 * scale)
        let drawHeight = ceil(bounding.height)

        let centerY: CGFloat
        if frameStyle == .cinemaWide {
            // Theater-authentic placement centered cleanly inside the lower black letterbox band
            let bandH = fullRect.height - contentMaxY
            centerY = contentMaxY + bandH * 0.28
        } else {
            // Placed cleanly near the lower center of the canvas image zone, lifted above corner stamps
            let bottomOffset: CGFloat = hasDateStamp ? (108.0 * scale) : (64.0 * scale)
            centerY = contentMaxY - bottomOffset
        }

        let drawRect = CGRect(
            x: fullRect.midX - drawWidth * 0.5,
            y: centerY - drawHeight * 0.5,
            width: drawWidth,
            height: drawHeight
        )

        ctx.saveGState()
        ctx.setShadow(
            offset: CGSize(width: 0, height: 3.0 * scale),
            blur: 10.0 * scale,
            color: dropShadow.cgColor
        )
        attrStr.draw(in: drawRect)
        ctx.restoreGState()
    }

    // MARK: - 90s Quartz LED Warm-Orange Date Stamp

    private static func dateStampTargetWindow(windows: [CGRect], layoutMode: LayoutMode) -> CGRect? {
        switch layoutMode {
        case .singleFrame, .verticalDual, .horizontalDual, .dualFrontBack,
             .verticalTri, .horizontalTri, .magazineSplit:
            return windows.last
        }
    }

    private static func drawQuartzDateStamp(
        in ctx: CGContext,
        text: String,
        windowRect: CGRect,
        scale: CGFloat
    ) {
        let font = UIFont.monospacedDigitSystemFont(ofSize: 33.0 * scale, weight: .semibold)
        let outerGlowColor = UIColor(red: 1.00, green: 0.28, blue: 0.04, alpha: 0.85)
        let innerGlowColor = UIColor(red: 1.00, green: 0.45, blue: 0.10, alpha: 0.90)
        let coreColor = UIColor(red: 1.00, green: 0.68, blue: 0.28, alpha: 0.95)

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .kern: 3.0 * scale
        ]

        let sample = NSAttributedString(string: text, attributes: baseAttrs)
        let textSize = sample.size()

        let paddingX: CGFloat = 32.0 * scale
        let paddingY: CGFloat = 24.0 * scale
        let drawPoint = CGPoint(
            x: windowRect.maxX - textSize.width - paddingX,
            y: windowRect.maxY - textSize.height - paddingY
        )

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 14.0 * scale, color: outerGlowColor.cgColor)
        var haloAttrs = baseAttrs
        haloAttrs[.foregroundColor] = UIColor(red: 1.00, green: 0.36, blue: 0.06, alpha: 0.72)
        NSAttributedString(string: text, attributes: haloAttrs).draw(at: drawPoint)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 4.5 * scale, color: innerGlowColor.cgColor)
        var coreAttrs = baseAttrs
        coreAttrs[.foregroundColor] = coreColor
        NSAttributedString(string: text, attributes: coreAttrs).draw(at: drawPoint)
        ctx.restoreGState()
    }

    // MARK: - Shared Drawing Primitives

    private static func cutoutWindow(in ctx: CGContext, rect: CGRect, cornerRadius: CGFloat) {
        ctx.saveGState()
        let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius).cgPath
        ctx.addPath(path)
        ctx.setBlendMode(.clear)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func drawSubtleSpeckles(
        in ctx: CGContext,
        fullRect: CGRect,
        scale: CGFloat,
        color: (CGFloat, CGFloat, CGFloat, CGFloat),
        count: Int,
        seedValue: UInt64
    ) {
        var seed = seedValue
        func nextRand() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) & 0xFFFF) / 65535.0
        }
        ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: color.3)
        for _ in 0..<count {
            let rx = nextRand() * fullRect.width
            let ry = nextRand() * fullRect.height
            let rw = (1.0 + nextRand() * 3.0) * scale
            ctx.fill(CGRect(x: rx, y: ry, width: rw, height: rw))
        }
    }

    private static func drawCenteredText(
        _ text: String,
        at point: CGPoint,
        font: UIFont,
        color: UIColor,
        kern: CGFloat
    ) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .kern: kern
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let size = attrStr.size()
        attrStr.draw(at: CGPoint(x: point.x - size.width / 2.0, y: point.y - size.height / 2.0))
    }

    // MARK: - Inner Gate Vignette (Classic Film)

    private static func drawInnerGateVignette(
        in ctx: CGContext,
        rect: CGRect,
        scale: CGFloat,
        colorSpace: CGColorSpace
    ) {
        let feather: CGFloat = 34.0 * scale
        let corner: CGFloat = 5.0 * scale
        let clipPath = UIBezierPath(roundedRect: rect, cornerRadius: corner).cgPath

        ctx.saveGState()
        ctx.addPath(clipPath)
        ctx.clip()

        let edgeDark = CGColor(colorSpace: colorSpace, components: [0.02, 0.02, 0.02, 0.62])!
        let midSoft = CGColor(colorSpace: colorSpace, components: [0.02, 0.02, 0.02, 0.16])!
        let clear = CGColor(colorSpace: colorSpace, components: [0.02, 0.02, 0.02, 0.0])!

        guard let grad = CGGradient(
            colorsSpace: colorSpace,
            colors: [edgeDark, midSoft, clear] as CFArray,
            locations: [0.0, 0.42, 1.0]
        ) else {
            ctx.restoreGState()
            return
        }

        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.minY + feather), options: [])
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.maxY), end: CGPoint(x: rect.midX, y: rect.maxY - feather), options: [])
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.midY), end: CGPoint(x: rect.minX + feather, y: rect.midY), options: [])
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.maxX, y: rect.midY), end: CGPoint(x: rect.maxX - feather, y: rect.midY), options: [])

        ctx.setStrokeColor(red: 0.04, green: 0.04, blue: 0.045, alpha: 0.9)
        ctx.setLineWidth(3.0 * scale)
        ctx.addPath(clipPath)
        ctx.strokePath()

        ctx.restoreGState()
    }

    // MARK: - Vintage Amber Film Edge Markings (Classic Film across all 4 LayoutModes)

    private static func drawAmberEdgeMarkings(
        in ctx: CGContext,
        windows: [CGRect],
        canvasSize: CGSize,
        marginX: CGFloat,
        layoutMode: LayoutMode,
        scale: CGFloat,
        typography: BorderTypography,
        footerMetaText: String?
    ) {
        let amberColor = UIColor(red: 0.87, green: 0.56, blue: 0.24, alpha: 0.88)
        let amberDim = UIColor(red: 0.84, green: 0.52, blue: 0.22, alpha: 0.62)
        let glowColor = UIColor(red: 0.95, green: 0.48, blue: 0.14, alpha: 0.55)

        let titleFont = UIFont.monospacedSystemFont(ofSize: 22.0 * scale, weight: .semibold)
        let numFont = UIFont.monospacedSystemFont(ofSize: 24.0 * scale, weight: .bold)
        let smallFont = UIFont.monospacedSystemFont(ofSize: 18.0 * scale, weight: .medium)

        func drawText(_ text: String, at point: CGPoint, angle: CGFloat, font: UIFont, color: UIColor) {
            ctx.saveGState()
            ctx.translateBy(x: point.x, y: point.y)
            ctx.rotate(by: angle)
            ctx.setShadow(offset: .zero, blur: 5.0 * scale, color: glowColor.cgColor)

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .kern: 3.0 * scale
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let size = attrStr.size()
            attrStr.draw(at: CGPoint(x: -size.width / 2.0, y: -size.height / 2.0))
            ctx.restoreGState()
        }

        let leftEdgeX: CGFloat = marginX * 0.5
        let rightEdgeX: CGFloat = canvasSize.width - marginX * 0.5
        let frameNumbers = ["41", "42", "43"]
        let frameCodes = ["41A", "42A", "43A"]

        switch layoutMode {
        case .singleFrame:
            if let rect = windows.first {
                drawText("▸ 01", at: CGPoint(x: leftEdgeX, y: rect.midY), angle: -.pi / 2, font: numFont, color: amberColor)
                drawText(typography.primaryStamp, at: CGPoint(x: leftEdgeX, y: rect.minY + 260.0 * scale), angle: -.pi / 2, font: titleFont, color: amberColor)
                drawText(typography.lowerStamp, at: CGPoint(x: leftEdgeX, y: rect.maxY - 240.0 * scale), angle: -.pi / 2, font: titleFont, color: amberDim)
                drawText("01A", at: CGPoint(x: rightEdgeX, y: rect.midY), angle: .pi / 2, font: smallFont, color: amberDim)
                drawText(typography.rightStamp, at: CGPoint(x: rightEdgeX, y: rect.minY + 250.0 * scale), angle: .pi / 2, font: smallFont, color: amberDim)
            }

        case .verticalDual:
            let labels = ["01", "02"]
            let codes = ["01A", "02A"]
            for (idx, rect) in windows.prefix(2).enumerated() {
                drawText("▸ \(labels[idx])", at: CGPoint(x: leftEdgeX, y: rect.midY), angle: -.pi / 2, font: numFont, color: amberColor)
                drawText(idx == 0 ? typography.primaryStamp : typography.lowerStamp, at: CGPoint(x: leftEdgeX, y: rect.minY + 220.0 * scale), angle: -.pi / 2, font: titleFont, color: idx == 0 ? amberColor : amberDim)
                drawText(codes[idx], at: CGPoint(x: rightEdgeX, y: rect.midY), angle: .pi / 2, font: smallFont, color: amberDim)
                if idx == 0 {
                    drawText(typography.rightStamp, at: CGPoint(x: rightEdgeX, y: rect.minY + 220.0 * scale), angle: .pi / 2, font: smallFont, color: amberDim)
                }
            }
            if windows.count == 2 {
                let gapY = (windows[0].maxY + windows[1].minY) / 2.0
                drawText("◆", at: CGPoint(x: leftEdgeX, y: gapY), angle: 0, font: smallFont, color: amberDim)
                drawText("◆", at: CGPoint(x: rightEdgeX, y: gapY), angle: 0, font: smallFont, color: amberDim)
            }

        case .horizontalDual:
            let topRailY: CGFloat = (windows.first?.minY ?? 136.0 * scale) * 0.52
            let dualNums = ["01", "02"]
            let dualCodes = ["01A", "02A"]
            for (idx, rect) in windows.prefix(2).enumerated() {
                drawText("▸ \(dualNums[idx])", at: CGPoint(x: rect.minX + 90.0 * scale, y: topRailY), angle: 0, font: numFont, color: amberColor)
                drawText(dualCodes[idx], at: CGPoint(x: rect.maxX - 90.0 * scale, y: topRailY), angle: 0, font: smallFont, color: amberDim)
            }
            drawText(typography.primaryStamp, at: CGPoint(x: canvasSize.width * 0.5, y: topRailY), angle: 0, font: titleFont, color: amberColor)

        case .horizontalTri:
            // Horizontal film strip: amber stock markings along top rail & frame numbers above each gate
            let topRailY: CGFloat = (windows.first?.minY ?? 136.0 * scale) * 0.52
            for (idx, rect) in windows.enumerated() {
                drawText("▸ \(frameNumbers[min(idx, 2)])", at: CGPoint(x: rect.minX + 90.0 * scale, y: topRailY), angle: 0, font: numFont, color: amberColor)
                drawText(frameCodes[min(idx, 2)], at: CGPoint(x: rect.maxX - 90.0 * scale, y: topRailY), angle: 0, font: smallFont, color: amberDim)
            }
            drawText(typography.primaryStamp, at: CGPoint(x: canvasSize.width * 0.5, y: topRailY), angle: 0, font: titleFont, color: amberColor)

        case .magazineSplit:
            // Magazine split: left & right vertical rails synced to hero top + lower pair
            if let hero = windows.first {
                drawText("▸ 01", at: CGPoint(x: leftEdgeX, y: hero.midY), angle: -.pi / 2, font: numFont, color: amberColor)
                drawText(typography.primaryStamp, at: CGPoint(x: leftEdgeX, y: hero.minY + 230.0 * scale), angle: -.pi / 2, font: titleFont, color: amberColor)
                drawText("01A", at: CGPoint(x: rightEdgeX, y: hero.midY), angle: .pi / 2, font: smallFont, color: amberDim)
                drawText(typography.rightStamp, at: CGPoint(x: rightEdgeX, y: hero.minY + 220.0 * scale), angle: .pi / 2, font: smallFont, color: amberDim)
            }
            if windows.count >= 3 {
                let sub = windows[1]
                drawText("▸ 02", at: CGPoint(x: leftEdgeX, y: sub.midY), angle: -.pi / 2, font: numFont, color: amberColor)
                drawText(typography.lowerStamp, at: CGPoint(x: leftEdgeX, y: sub.maxY - 200.0 * scale), angle: -.pi / 2, font: titleFont, color: amberDim)
                drawText("03A", at: CGPoint(x: rightEdgeX, y: sub.midY), angle: .pi / 2, font: smallFont, color: amberDim)
            }

        case .dualFrontBack:
            let labels = ["01", "02"]
            let tags = ["REAR", "FRONT"]
            for (idx, rect) in windows.prefix(2).enumerated() {
                drawText("▸ \(labels[idx])", at: CGPoint(x: leftEdgeX, y: rect.midY), angle: -.pi / 2, font: numFont, color: amberColor)
                drawText(idx == 0 ? typography.primaryStamp : typography.secondaryStamp, at: CGPoint(x: leftEdgeX, y: rect.minY + 210.0 * scale), angle: -.pi / 2, font: titleFont, color: idx == 0 ? amberColor : amberDim)
                drawText(tags[idx], at: CGPoint(x: rightEdgeX, y: rect.midY), angle: .pi / 2, font: smallFont, color: amberDim)
            }

        case .verticalTri:
            for (idx, rect) in windows.enumerated() {
                let numY = rect.midY
                drawText("▸ \(frameNumbers[min(idx, 2)])", at: CGPoint(x: leftEdgeX, y: numY), angle: -.pi / 2, font: numFont, color: amberColor)

                if idx == 0 {
                    drawText(typography.primaryStamp, at: CGPoint(x: leftEdgeX, y: rect.minY + 230.0 * scale), angle: -.pi / 2, font: titleFont, color: amberColor)
                } else if idx == 1 {
                    drawText(typography.secondaryStamp, at: CGPoint(x: leftEdgeX, y: rect.minY + 200.0 * scale), angle: -.pi / 2, font: titleFont, color: amberDim)
                } else {
                    drawText(typography.lowerStamp, at: CGPoint(x: leftEdgeX, y: rect.maxY - 210.0 * scale), angle: -.pi / 2, font: titleFont, color: amberColor)
                }

                drawText(frameCodes[min(idx, 2)], at: CGPoint(x: rightEdgeX, y: rect.midY), angle: .pi / 2, font: smallFont, color: amberDim)
                if idx == 1 {
                    drawText(typography.rightStamp, at: CGPoint(x: rightEdgeX, y: rect.minY + 210.0 * scale), angle: .pi / 2, font: smallFont, color: amberDim)
                }
            }

            if windows.count == 3 {
                let gap1Y = (windows[0].maxY + windows[1].minY) / 2.0
                let gap2Y = (windows[1].maxY + windows[2].minY) / 2.0
                drawText("◆", at: CGPoint(x: leftEdgeX, y: gap1Y), angle: 0, font: smallFont, color: amberDim)
                drawText("◆", at: CGPoint(x: leftEdgeX, y: gap2Y), angle: 0, font: smallFont, color: amberDim)
                drawText("◆", at: CGPoint(x: rightEdgeX, y: gap1Y), angle: 0, font: smallFont, color: amberDim)
                drawText("◆", at: CGPoint(x: rightEdgeX, y: gap2Y), angle: 0, font: smallFont, color: amberDim)
            }
        }

        // Top registration sprocket ticks for portrait layouts
        if layoutMode != .horizontalTri && layoutMode != .horizontalDual {
            ctx.saveGState()
            ctx.setFillColor(amberDim.cgColor)
            ctx.setShadow(offset: .zero, blur: 4.0 * scale, color: glowColor.cgColor)
            for offset in stride(from: -180.0, through: 180.0, by: 60.0) {
                let tx = canvasSize.width / 2.0 + CGFloat(offset) * scale
                ctx.fill(CGRect(x: tx - 1.5 * scale, y: 54.0 * scale, width: 3.0 * scale, height: 14.0 * scale))
            }
            ctx.restoreGState()
        }

        // Bottom metadata bar (film stock + city + focal length)
        let footerText: String
        if let meta = footerMetaText {
            footerText = "TRISHOT  ·  \(typography.stockBadge)  ·  \(meta)"
        } else {
            footerText = typography.footerStamp
        }
        let contentMaxY = windows.map(\.maxY).max() ?? (canvasSize.height - 110.0 * scale)
        let footerY = contentMaxY + (canvasSize.height - contentMaxY) * 0.54
        drawText(footerText, at: CGPoint(x: canvasSize.width / 2.0, y: footerY), angle: 0, font: smallFont, color: amberDim)
    }
}
