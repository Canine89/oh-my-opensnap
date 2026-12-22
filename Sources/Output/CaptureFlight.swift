import AppKit

/// 캡처가 잡힌 자리에서 셔터처럼 번쩍인 뒤, 잡힌 그림이 그대로 썸네일 HUD 자리로 날아가 안착하는 연출.
/// "무엇이 잡혔고 어디로 갔는지"를 글 없이 보여 준다. 입력은 전혀 가로채지 않는다.
@MainActor
final class CaptureFlight {
    private static var live: [CaptureFlight] = []
    private static let duration: TimeInterval = 0.46

    private let window: NSPanel

    /// `from`/`to`는 AppKit 화면 좌표. `to`는 그림이 놓일 실제 사각형(비율 유지)이어야 한다.
    static func run(image: CGImage, from: CGRect, to: CGRect, on screen: NSScreen, landing: @escaping () -> Void) {
        guard !Motion.isReduced, from.width > 2, from.height > 2, to.width > 2, to.height > 2 else {
            landing()
            return
        }
        let flight = CaptureFlight(screen: screen)
        live.append(flight)
        flight.start(image: image, from: from, to: to, landing: landing)
    }

    private init(screen: NSScreen) {
        window = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        // 라이브러리 창이 바로 열려도 그 위를 지나가야 한다.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        window.contentView = view
    }

    private func start(image: CGImage, from: CGRect, to: CGRect, landing: @escaping () -> Void) {
        guard let root = window.contentView?.layer else { finish(landing); return }
        let origin = window.frame.origin
        let source = from.offsetBy(dx: -origin.x, dy: -origin.y)
        let target = to.offsetBy(dx: -origin.x, dy: -origin.y)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let photo = CALayer()
        photo.contentsGravity = .resize
        photo.contents = image
        photo.minificationFilter = .trilinear
        photo.masksToBounds = true
        photo.cornerCurve = .continuous
        // 모서리를 깎는 레이어는 그림자를 못 그리므로 한 겹 감싼다.
        let carrier = CALayer()
        carrier.shadowColor = NSColor.black.cgColor
        carrier.shadowOpacity = 0.45
        carrier.shadowRadius = 22
        carrier.shadowOffset = CGSize(width: 0, height: -10)
        carrier.bounds = CGRect(origin: .zero, size: target.size)
        carrier.position = CGPoint(x: target.midX, y: target.midY)
        photo.bounds = carrier.bounds
        photo.position = CGPoint(x: carrier.bounds.midX, y: carrier.bounds.midY)
        photo.cornerRadius = Brand.innerCornerRadius
        carrier.addSublayer(photo)

        let flash = CALayer()
        flash.frame = source
        flash.backgroundColor = NSColor.white.cgColor
        flash.opacity = 0
        root.addSublayer(carrier)
        root.addSublayer(flash)
        CATransaction.commit()

        window.orderFrontRegardless()

        let flashFade = CABasicAnimation(keyPath: "opacity")
        flashFade.fromValue = 0.55
        flashFade.toValue = 0
        flashFade.duration = 0.24
        flashFade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        flash.add(flashFade, forKey: "flash")

        func fly(_ layer: CALayer, _ keyPath: String, _ from: Any, _ to: Any) {
            layer.add(Motion.spring(keyPath, from: from, to: to, duration: Self.duration, bounce: 0.12), forKey: keyPath)
        }
        let sourceSize = CGRect(origin: .zero, size: source.size)
        fly(carrier, "position", CGPoint(x: source.midX, y: source.midY), carrier.position)
        fly(carrier, "bounds", sourceSize, carrier.bounds)
        fly(photo, "position", CGPoint(x: source.width / 2, y: source.height / 2), photo.position)
        fly(photo, "bounds", sourceSize, photo.bounds)
        fly(photo, "cornerRadius", 0, Brand.innerCornerRadius)

        // 스프링이 눈에 띄게 멈춘 시점에 진짜 썸네일로 바꿔치기한다.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration + 0.12) { self.finish(landing) }
    }

    private func finish(_ landing: () -> Void) {
        landing()
        window.contentView = nil
        window.close()
        Self.live.removeAll { $0 === self }
    }
}
