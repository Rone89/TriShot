import SwiftUI
import UIKit
import AVFoundation

/// Native UIKit `UIScrollView`-backed photo viewer supporting:
/// - Two-finger pinch-to-zoom (`1.0×` – `6.0×`) anchored at the pinch midpoint
/// - Single-finger pan/drag with inertial deceleration and strict edge clamping
/// - Double-tap to toggle `2.5×` zoom at the tapped location
/// - Seamless in-place image swapping (e.g. Darkroom A/B original comparison without losing zoom/pan)
/// - Optional aligned Live Photo `AVPlayer` playback on long press
struct ZoomablePhotoView: UIViewRepresentable {
    let image: UIImage
    var livePlayer: AVPlayer? = nil
    var isPlayingLiveMotion: Bool = false
    var canPlayLive: Bool = false
    var maxZoomScale: CGFloat = 6.0
    var cornerRadius: CGFloat = 8.0
    var onLiveHoldChanged: ((Bool) -> Void)? = nil
    var onZoomScaleChanged: ((CGFloat) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(
            canPlayLive: canPlayLive,
            onLiveHoldChanged: onLiveHoldChanged,
            onZoomScaleChanged: onZoomScaleChanged
        )
    }

    func makeUIView(context: Context) -> ZoomableImageScrollView {
        let scrollView = ZoomableImageScrollView()
        scrollView.maximumZoomScale = maxZoomScale
        scrollView.imageCornerRadius = cornerRadius
        scrollView.delegate = context.coordinator
        scrollView.setImage(image)
        scrollView.updateLivePlayer(livePlayer, isPlaying: isPlayingLiveMotion)

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.22
        longPress.allowableMovement = 14.0
        longPress.delegate = context.coordinator
        scrollView.addGestureRecognizer(longPress)

        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateUIView(_ uiView: ZoomableImageScrollView, context: Context) {
        context.coordinator.canPlayLive = canPlayLive
        context.coordinator.onLiveHoldChanged = onLiveHoldChanged
        context.coordinator.onZoomScaleChanged = onZoomScaleChanged

        uiView.maximumZoomScale = maxZoomScale
        uiView.imageCornerRadius = cornerRadius
        uiView.setImage(image)
        uiView.updateLivePlayer(livePlayer, isPlaying: isPlayingLiveMotion)
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var scrollView: ZoomableImageScrollView?
        var canPlayLive: Bool
        var onLiveHoldChanged: ((Bool) -> Void)?
        var onZoomScaleChanged: ((CGFloat) -> Void)?
        private var isLivePressActive = false

        init(
            canPlayLive: Bool,
            onLiveHoldChanged: ((Bool) -> Void)?,
            onZoomScaleChanged: ((CGFloat) -> Void)?
        ) {
            self.canPlayLive = canPlayLive
            self.onLiveHoldChanged = onLiveHoldChanged
            self.onZoomScaleChanged = onZoomScaleChanged
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomableImageScrollView)?.imageContainerView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let zoomScroll = scrollView as? ZoomableImageScrollView else { return }
            zoomScroll.centerContent()
            if zoomScroll.zoomScale > 1.05 && isLivePressActive {
                isLivePressActive = false
                onLiveHoldChanged?(false)
            }
            onZoomScaleChanged?(zoomScroll.zoomScale)
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if let zoomScroll = scrollView as? ZoomableImageScrollView {
                zoomScroll.centerContent()
            }
            onZoomScaleChanged?(scale)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer {
                guard canPlayLive, let sv = scrollView else { return false }
                return sv.zoomScale <= 1.05
            }
            return true
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let sv = scrollView else { return }
            if sv.zoomScale > 1.05 {
                sv.setZoomScale(1.0, animated: true)
            } else {
                let targetScale = min(sv.maximumZoomScale, 2.5)
                let tapInContainer = gesture.location(in: sv.imageContainerView)
                let zoomW = sv.bounds.width / targetScale
                let zoomH = sv.bounds.height / targetScale
                let zoomRect = CGRect(
                    x: tapInContainer.x - zoomW * 0.5,
                    y: tapInContainer.y - zoomH * 0.5,
                    width: zoomW,
                    height: zoomH
                )
                sv.zoom(to: zoomRect, animated: true)
            }
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard canPlayLive else {
                if isLivePressActive {
                    isLivePressActive = false
                    onLiveHoldChanged?(false)
                }
                return
            }
            switch gesture.state {
            case .began:
                isLivePressActive = true
                onLiveHoldChanged?(true)
            case .ended, .cancelled, .failed:
                if isLivePressActive {
                    isLivePressActive = false
                    onLiveHoldChanged?(false)
                }
            default:
                break
            }
        }
    }
}

/// Custom `UIScrollView` that maintains an aspect-fitted `UIImageView` + optional `AVPlayerLayer`
/// with smooth pinch zoom, single-finger drag, and centered content insets.
final class ZoomableImageScrollView: UIScrollView {
    final class LivePlayerOverlayView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    let imageContainerView = UIView()
    private let imageView = UIImageView()
    private let livePlayerView = LivePlayerOverlayView()

    private var lastLayoutSize: CGSize = .zero
    private var lastImageAspect: CGFloat = 0

    var imageCornerRadius: CGFloat = 8.0 {
        didSet {
            imageContainerView.layer.cornerRadius = imageCornerRadius
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bounces = true
        bouncesZoom = true
        alwaysBounceHorizontal = true
        alwaysBounceVertical = true
        minimumZoomScale = 1.0
        maximumZoomScale = 6.0
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        clipsToBounds = true

        imageContainerView.backgroundColor = .clear
        imageContainerView.layer.cornerRadius = imageCornerRadius
        imageContainerView.layer.masksToBounds = true

        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .clear
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        livePlayerView.backgroundColor = .clear
        livePlayerView.playerLayer.videoGravity = .resizeAspectFill
        livePlayerView.alpha = 0.0
        livePlayerView.isUserInteractionEnabled = false
        livePlayerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        imageContainerView.addSubview(imageView)
        imageContainerView.addSubview(livePlayerView)
        addSubview(imageContainerView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ newImage: UIImage) {
        let newAspect = newImage.size.width / max(1.0, newImage.size.height)
        let aspectChanged = abs(newAspect - lastImageAspect) > 0.015
        imageView.image = newImage

        if aspectChanged {
            lastImageAspect = newAspect
            if bounds.width > 1 && bounds.height > 1 {
                resetLayoutForCurrentImage()
            } else {
                setNeedsLayout()
            }
        }
    }

    func updateLivePlayer(_ player: AVPlayer?, isPlaying: Bool) {
        if livePlayerView.playerLayer.player !== player {
            livePlayerView.playerLayer.player = player
        }
        let targetAlpha: CGFloat = (player != nil && isPlaying) ? 1.0 : 0.0
        if abs(livePlayerView.alpha - targetAlpha) > 0.01 {
            UIView.animate(withDuration: 0.16) {
                self.livePlayerView.alpha = targetAlpha
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1 && bounds.height > 1 else { return }

        if abs(bounds.size.width - lastLayoutSize.width) > 0.5 ||
           abs(bounds.size.height - lastLayoutSize.height) > 0.5 {
            lastLayoutSize = bounds.size
            resetLayoutForCurrentImage()
        } else {
            centerContent()
        }
    }

    private func resetLayoutForCurrentImage() {
        guard bounds.width > 1 && bounds.height > 1 else { return }
        let aspect = lastImageAspect > 0.01 ? lastImageAspect : (bounds.width / bounds.height)
        let viewAspect = bounds.width / bounds.height

        let fittedSize: CGSize
        if aspect > viewAspect {
            let w = bounds.width
            fittedSize = CGSize(width: w, height: w / aspect)
        } else {
            let h = bounds.height
            fittedSize = CGSize(width: h * aspect, height: h)
        }

        zoomScale = 1.0
        imageContainerView.transform = .identity
        imageContainerView.frame = CGRect(origin: .zero, size: fittedSize)
        imageView.frame = imageContainerView.bounds
        livePlayerView.frame = imageContainerView.bounds
        contentSize = fittedSize
        centerContent()
        contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    }

    func centerContent() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        let targetInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
        if contentInset != targetInset {
            contentInset = targetInset
        }
    }
}
