#if canImport(UIKit)
import AVFoundation
import UIKit

/// Shows a player's display layer, rotated so the picture is upright and fitted to the view.
public final class PlayerView: UIView {
    public var displayLayer: AVSampleBufferDisplayLayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let displayLayer {
                layer.addSublayer(displayLayer)
            }
            setNeedsLayout()
        }
    }

    /// Clockwise rotation in degrees.
    public var rotation: UInt16 = 0 {
        didSet {
            if rotation != oldValue { setNeedsLayout() }
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        // The app's background tone from the asset catalog; black as a fallback outside the app.
        backgroundColor = UIColor(named: "RWBackground") ?? .black
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard let displayLayer else { return }
        CATransaction.begin()
        // Inside a view animation (a tile growing to full screen) the picture follows along;
        // otherwise it snaps, so rotation changes do not swing.
        let duration = UIView.inheritedAnimationDuration
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        let quarterTurns = Int(rotation / 90) % 4
        let size = quarterTurns % 2 == 1 ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        displayLayer.setAffineTransform(.identity)
        displayLayer.bounds = CGRect(origin: .zero, size: size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2))
        CATransaction.commit()
    }
}
#endif
