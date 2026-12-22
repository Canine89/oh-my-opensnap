import AppKit
import QuartzCore

/// 앱 전체가 공유하는 모션 언어. 떠오르는 것은 스프링, 상태가 바뀌는 것은 짧은 이징으로 통일한다.
/// 시스템의 "동작 줄이기"가 켜져 있으면 이동·확대는 모두 빼고 페이드만 남긴다.
enum Motion {
    static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// 호버·누름 같은 상태 변화.
    static let quick: TimeInterval = 0.14
    /// 하이라이트가 창 사이를 옮겨 가는 시간. 조준을 방해하지 않게 짧게 둔다.
    static let morph: TimeInterval = 0.16

    static func spring(_ keyPath: String, from: Any?, to: Any?,
                       duration: TimeInterval = 0.38, bounce: CGFloat = 0.22) -> CASpringAnimation {
        let animation = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
        animation.keyPath = keyPath
        animation.fromValue = from
        animation.toValue = to
        return animation
    }

    static func easeOut(_ progress: CGFloat) -> CGFloat {
        let t = 1 - min(max(progress, 0), 1)
        return 1 - t * t * t
    }

    /// 살짝 넘쳤다가 제자리로 오는 이징(핸들이 톡 튀어나오는 느낌).
    static func easeOutBack(_ progress: CGFloat) -> CGFloat {
        let t = min(max(progress, 0), 1) - 1
        let overshoot: CGFloat = 1.7
        return 1 + (overshoot + 1) * t * t * t + overshoot * t * t
    }

    static func interpolate(_ from: CGRect, _ to: CGRect, _ progress: CGFloat) -> CGRect {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
        return CGRect(x: mix(from.minX, to.minX), y: mix(from.minY, to.minY),
                      width: mix(from.width, to.width), height: mix(from.height, to.height))
    }

    /// 레이어의 앵커 위치와 무관하게 가운데를 기준으로 확대/축소(+세로 이동)하는 변환.
    static func centered(scale: CGFloat, dy: CGFloat = 0, in layer: CALayer) -> CATransform3D {
        let x = (0.5 - layer.anchorPoint.x) * layer.bounds.width
        let y = (0.5 - layer.anchorPoint.y) * layer.bounds.height
        var transform = CATransform3DMakeTranslation(x, y + dy, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        return CATransform3DTranslate(transform, -x, -y, 0)
    }

    /// 떠오르는 표면(HUD·토스트)의 등장. 모델 값은 건드리지 않아 중간에 끊겨도 제자리에 남는다.
    static func popIn(_ view: NSView, scale: CGFloat = 0.92, dy: CGFloat = -8) {
        guard let layer = view.layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Motion.quick
        layer.add(fade, forKey: "motion.fade")
        guard !isReduced else { return }
        layer.add(spring("transform",
                         from: centered(scale: scale, dy: dy, in: layer),
                         to: CATransform3DIdentity), forKey: "motion.pop")
    }

    /// 누르고 있는 동안 살짝 줄고, 떼면 스프링으로 돌아온다.
    static func setPressed(_ pressed: Bool, on view: NSView, scale: CGFloat = 0.95) {
        guard !isReduced, let layer = view.layer else { return }
        let target = pressed ? centered(scale: scale, in: layer) : CATransform3DIdentity
        let current = layer.presentation()?.transform ?? layer.transform
        layer.add(spring("transform", from: current, to: target,
                         duration: pressed ? 0.16 : 0.34, bounce: pressed ? 0 : 0.4), forKey: "motion.press")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
    }

    /// 레이어 색을 부드럽게 바꾼다. (AppKit 백킹 레이어는 암시적 애니메이션이 꺼져 있다)
    static func animate(_ layer: CALayer, _ keyPath: String, to value: CGColor?) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = layer.presentation()?.value(forKeyPath: keyPath) ?? layer.value(forKeyPath: keyPath)
        animation.toValue = value
        animation.duration = quick
        layer.add(animation, forKey: "motion." + keyPath)
        layer.setValue(value, forKeyPath: keyPath)
    }
}
