import SwiftUI
import MetalKit

/// SwiftUI wrapper around MTKView connected to TriShotRenderer,
/// supporting tap-to-focus, long-press AE/AF lock (0.5s), and vertical drag-to-adjust exposure compensation.
struct TriShotMetalView: UIViewRepresentable {
    let renderer: TriShotRenderer
    let isExposureDragEnabled: Bool
    let onTap: (CGPoint, CGPoint, CGSize) -> Void       // (normalizedUV, localViewPoint, viewSize)
    let onLongPress: (CGPoint, CGPoint, CGSize) -> Void // (normalizedUV, localViewPoint, viewSize)
    let onExposureDragBegan: () -> Void
    let onExposureDragChanged: (CGFloat) -> Void        // cumulative vertical translation (up is negative)
    let onExposureDragEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isExposureDragEnabled: isExposureDragEnabled,
            onTap: onTap,
            onLongPress: onLongPress,
            onExposureDragBegan: onExposureDragBegan,
            onExposureDragChanged: onExposureDragChanged,
            onExposureDragEnded: onExposureDragEnded
        )
    }

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: renderer.device)
        mtkView.contentMode = .scaleToFill
        mtkView.isOpaque = true
        mtkView.backgroundColor = UIColor(red: 0.035, green: 0.035, blue: 0.038, alpha: 1.0)
        renderer.attach(to: mtkView)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        mtkView.addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.5
        longPress.allowableMovement = 18.0
        mtkView.addGestureRecognizer(longPress)

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        mtkView.addGestureRecognizer(pan)

        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.isExposureDragEnabled = isExposureDragEnabled
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
        context.coordinator.onExposureDragBegan = onExposureDragBegan
        context.coordinator.onExposureDragChanged = onExposureDragChanged
        context.coordinator.onExposureDragEnded = onExposureDragEnded
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isExposureDragEnabled: Bool
        var onTap: (CGPoint, CGPoint, CGSize) -> Void
        var onLongPress: (CGPoint, CGPoint, CGSize) -> Void
        var onExposureDragBegan: () -> Void
        var onExposureDragChanged: (CGFloat) -> Void
        var onExposureDragEnded: () -> Void

        init(
            isExposureDragEnabled: Bool,
            onTap: @escaping (CGPoint, CGPoint, CGSize) -> Void,
            onLongPress: @escaping (CGPoint, CGPoint, CGSize) -> Void,
            onExposureDragBegan: @escaping () -> Void,
            onExposureDragChanged: @escaping (CGFloat) -> Void,
            onExposureDragEnded: @escaping () -> Void
        ) {
            self.isExposureDragEnabled = isExposureDragEnabled
            self.onTap = onTap
            self.onLongPress = onLongPress
            self.onExposureDragBegan = onExposureDragBegan
            self.onExposureDragChanged = onExposureDragChanged
            self.onExposureDragEnded = onExposureDragEnded
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if let pan = gestureRecognizer as? UIPanGestureRecognizer {
                guard isExposureDragEnabled else { return false }
                let vel = pan.velocity(in: pan.view)
                return abs(vel.y) >= abs(vel.x) * 0.65
            }
            return true
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let loc = gesture.location(in: view)
            let normalized = CGPoint(
                x: max(0, min(1, loc.x / view.bounds.width)),
                y: max(0, min(1, loc.y / view.bounds.height))
            )
            onTap(normalized, loc, view.bounds.size)
        }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began else { return }
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return }
            let loc = gesture.location(in: view)
            let normalized = CGPoint(
                x: max(0, min(1, loc.x / view.bounds.width)),
                y: max(0, min(1, loc.y / view.bounds.height))
            )
            onLongPress(normalized, loc, view.bounds.size)
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                onExposureDragBegan()
            case .changed:
                let translationY = gesture.translation(in: view).y
                onExposureDragChanged(translationY)
            case .ended, .cancelled, .failed:
                onExposureDragEnded()
            default:
                break
            }
        }
    }
}
