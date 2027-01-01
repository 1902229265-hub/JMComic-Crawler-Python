import SwiftUI
import UIKit

enum PanelFocusPreference {
    static let dim = "reader.panel.dim"
    static let strength = "reader.panel.dimStrength"
    static let initialStrength = 0.65
}

// Rectangles are in viewport points. The normalized input is the detector's
// final, already padded reading window, including any joined neighbours.
struct PanelPose: Equatable {
    let page: CGRect
    let light: CGRect
    let focused: Bool

    static func fit(image: CGSize, window: CGRect, viewport: CGRect, safe: CGRect) -> PanelPose? {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return nil }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let valid = window.minX.isFinite && window.minY.isFinite &&
            window.maxX.isFinite && window.maxY.isFinite &&
            window.size.width > 0 && window.size.height > 0 && unit.contains(window)
        let box = valid ? window : unit
        let focused = box != unit
        let visible = safe.intersection(viewport)
        let room = visible.width > 16 && visible.height > 16 ? visible : viewport
        let width = focused ? min(viewport.width * 0.90, max(1, room.width - 16)) : room.width
        let height = focused ? min(viewport.height * 0.90, max(1, room.height - 16)) : room.height
        let zoom = min(width / (image.width * box.width), height / (image.height * box.height))
        let w = image.width * zoom
        let h = image.height * zoom
        guard w.isFinite, h.isFinite else { return nil }
        let page = CGRect(x: room.midX - box.midX * w, y: room.midY - box.midY * h, width: w, height: h)
        let light = CGRect(x: page.minX + box.minX * w, y: page.minY + box.minY * h,
                           width: box.width * w, height: box.height * h)
        return PanelPose(page: page, light: light, focused: focused)
    }

    // Composite successive feather bands to the requested opacity, not eight
    // copies of that opacity. Inside the window every band is transparent.
    static func bandOpacity(_ index: Int, count: Int, strength: Double) -> Float {
        let s = min(1, max(0, strength))
        func level(_ n: Int) -> Double {
            let t = Double(n) / Double(count)
            return s * t * t * (3 - 2 * t)
        }
        let previous = level(index)
        return Float((level(index + 1) - previous) / (1 - previous))
    }
}

struct PanelArtwork: View {
    let image: UIImage
    let window: CGRect
    @AppStorage(PanelFocusPreference.dim) private var dim = true
    @AppStorage(PanelFocusPreference.strength) private var strength = PanelFocusPreference.initialStrength
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            PanelViewport(image: image, target: window, darkness: dim ? strength : 0,
                          reduced: reduceMotion)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
    }
}

private struct PanelViewport: UIViewRepresentable {
    let image: UIImage
    let target: CGRect
    let darkness: Double
    let reduced: Bool

    func makeUIView(context: Context) -> PanelStage { PanelStage(frame: .zero) }
    func updateUIView(_ view: PanelStage, context: Context) {
        view.display(image, target: target, darkness: darkness, reduced: reduced)
    }
}

// Keep one full image layer. Only the outer viewport clips it. The light and
// page move in the same Core Animation transaction, with no animation queue.
private final class PanelStage: UIView {
    private let artwork = UIImageView()
    private let bands = (0..<8).map { _ in CAShapeLayer() }
    private let outline = CAShapeLayer()
    private var target = CGRect.zero
    private var darkness = 0.0
    private var reduced = false
    private var previous: PanelPose?
    private var lastStrength: Double?
    private var lastBounds = CGRect.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        artwork.contentMode = .scaleAspectFit
        addSubview(artwork)
        for band in bands {
            band.fillRule = .evenOdd
            band.fillColor = UIColor.black.cgColor
            layer.addSublayer(band)
        }
        outline.fillColor = nil
        outline.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        outline.lineWidth = 1
        outline.shadowColor = UIColor.black.cgColor
        outline.shadowRadius = 1.5
        outline.shadowOffset = .zero
        outline.shadowOpacity = 0.6
        layer.addSublayer(outline)
    }

    required init?(coder: NSCoder) { return nil }

    func display(_ image: UIImage, target: CGRect, darkness: Double, reduced: Bool) {
        if artwork.image !== image { artwork.image = image }
        if self.reduced != reduced { previous = nil }
        self.reduced = reduced
        self.target = target
        self.darkness = darkness
        setNeedsLayout()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The SwiftUI reader extends behind the sensor housing and home bar.
        // Keep the active text within the window's actual unobstructed area.
        let safe = window.map { convert($0.safeAreaLayoutGuide.layoutFrame, from: $0) }
            ?? safeAreaLayoutGuide.layoutFrame
        guard let image = artwork.image,
              let pose = PanelPose.fit(image: image.size, window: target, viewport: bounds, safe: safe)
        else { return }
        let strength = pose.focused ? darkness : 0
        let resized = bounds != lastBounds
        guard resized || previous != pose || strength != lastStrength else { return }
        let moving = !resized && previous != nil && previous != pose && window != nil
        let travel = moving && !reduced
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.removeAnimation(forKey: "panel.fade")
        if moving && reduced {
            let dissolve = CATransition()
            dissolve.type = .fade
            dissolve.duration = 0.22
            layer.add(dissolve, forKey: "panel.fade")
        }
        if resized || previous != pose {
            change(artwork.layer, keys: ["position", "bounds"], travel: travel) {
                artwork.frame = pose.page
            }
        }
        for (index, band) in bands.enumerated() {
            if resized { band.frame = bounds }
            let alpha = PanelPose.bandOpacity(index, count: bands.count, strength: strength)
            let path = UIBezierPath(rect: bounds.insetBy(dx: -16, dy: -16))
            path.append(edge(pose.light, outset: CGFloat(index) + 1))
            change(band, keys: ["path", "opacity"], travel: travel) {
                band.path = path.cgPath
                band.opacity = alpha
            }
        }
        if resized { outline.frame = bounds }
        change(outline, keys: ["path", "opacity"], travel: travel) {
            outline.path = edge(pose.light, outset: 1).cgPath
            outline.opacity = pose.focused ? 1 : 0
        }
        lastBounds = bounds
        lastStrength = strength
        previous = pose
    }

    private func edge(_ light: CGRect, outset: CGFloat) -> UIBezierPath {
        UIBezierPath(roundedRect: light.insetBy(dx: -outset, dy: -outset),
                     cornerRadius: outset + 1)
    }

    private func change(_ item: CALayer, keys: [String], travel: Bool, apply: () -> Void) {
        // Retarget from what the user sees, not the previous destination.
        let displayed = item.presentation() ?? item
        let start = keys.map { displayed.value(forKey: $0) }
        apply()
        for (i, key) in keys.enumerated() {
            let id = "panel." + key
            guard travel, let from = start[i] else {
                item.removeAnimation(forKey: id)
                continue
            }
            let motion = CABasicAnimation(keyPath: key)
            motion.fromValue = from
            motion.toValue = item.value(forKey: key)
            motion.duration = 0.35
            motion.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            item.add(motion, forKey: id)
        }
    }
}
