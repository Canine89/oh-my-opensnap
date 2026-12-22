import AppKit

/// 캡처 직후 우하단에 떠오르는 썸네일 HUD.
/// - 캡처한 화면에 뜨고, 잡힌 자리에서 그림이 날아와 안착한다(`CaptureFlight`).
/// - 연속 캡처는 위로 쌓이고, 아래 것이 사라지면 나머지가 내려온다.
/// - 커서를 올리면 사라지지 않고 빠른 동작(복사·고정·편집·Finder·삭제)이 나온다.
/// - 클릭하면 라이브러리에서 열고, 끌면 파일로 첨부되고, 오른쪽으로 쓸면 치워진다.
@MainActor
final class ThumbnailHUD {
    private static var liveHUDs: [ThumbnailHUD] = []
    private static let size = NSSize(width: 256, height: 196)
    private static let margin: CGFloat = 20
    private static let gap: CGFloat = 12
    private static let imageInset: CGFloat = 9
    private static let footerHeight: CGFloat = 36
    private static let restDelay: TimeInterval = 4

    private let panel: NSPanel
    private let container: HUDSurfaceView
    private let photoView: ThumbnailPhotoView
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let sizeLabel = NSTextField(labelWithString: "")
    private let actionBar = NSView()
    private let progress = CALayer()
    private let screen: NSScreen?
    private var actionButtons: [HUDIconButton] = []

    private var dismissWork: DispatchWorkItem?
    private var dismissed = false
    private var hovering = false
    private var dragging = false
    private var swipe: CGFloat = 0
    /// 라이브러리에 저장이 끝나면 채워진다. 파일이 필요한 동작은 그때부터 가능하다.
    private var fileURL: URL?
    private var delivered = false

    /// 캡처 결과를 보여 준다. `sourceRect`(AppKit 화면 좌표)가 있으면 그 자리에서 날아온다.
    static func show(_ image: NSImage, flight: CGImage? = nil, pixelSize: CGSize, sourceRect: CGRect? = nil) -> ThumbnailHUD {
        let screen = sourceRect.flatMap { rect in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }
        } ?? NSScreen.main ?? NSScreen.screens.first
        let hud = ThumbnailHUD(image: image, pixelSize: pixelSize, screen: screen)
        liveHUDs.append(hud)
        hud.present(flight: flight, sourceRect: sourceRect)
        return hud
    }

    private init(image: NSImage, pixelSize: CGSize, screen: NSScreen?) {
        self.screen = screen
        let size = Self.size
        container = HUDSurfaceView(frame: NSRect(origin: .zero, size: size))
        photoView = ThumbnailPhotoView(image: image,
                                       frame: NSRect(x: Self.imageInset, y: Self.footerHeight,
                                                     width: size.width - Self.imageInset * 2,
                                                     height: size.height - Self.footerHeight - Self.imageInset))
        panel = NSPanel(contentRect: NSRect(origin: Self.origin(at: Self.stackIndex(on: screen), on: screen), size: size),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        buildContent(pixelSize: pixelSize)
        panel.contentView = container
    }

    // MARK: 상태

    /// 클립보드 복사가 실제로 끝났을 때. 그 전에는 "복사됨"이라고 말하지 않는다.
    func markCopied() {
        delivered = true
        setStatus(symbol: "checkmark.circle.fill", tint: .systemGreen, text: loc("Copied", "복사됨"))
        if let layer = statusIcon.layer, !Motion.isReduced {
            layer.add(Motion.spring("transform", from: Motion.centered(scale: 0.4, in: layer), to: CATransform3DIdentity,
                                    duration: 0.36, bounce: 0.45), forKey: "motion.check")
        }
        scheduleDismissIfIdle(after: Self.restDelay)
    }

    func attach(_ url: URL) {
        fileURL = url
        actionButtons.forEach { $0.isEnabled = true }
    }

    // MARK: 구성

    private func buildContent(pixelSize: CGSize) {
        container.onClick = { [weak self] in self?.openInLibrary() }
        container.onHoverChanged = { [weak self] in self?.setHovering($0) }

        photoView.onClick = { [weak self] in self?.openInLibrary() }
        photoView.onSwipe = { [weak self] in self?.handleSwipe($0) }
        photoView.fileProvider = { [weak self] in
            guard let url = self?.fileURL else { return nil }
            return LibraryWindowController.shared.shareableFileURL(for: url)
        }
        photoView.onDragStateChanged = { [weak self] active, delivered in
            guard let self else { return }
            self.dragging = active
            if active { self.cancelScheduledDismiss() }
            else if delivered { self.dismiss() }
            else { self.scheduleDismissIfIdle(after: 1.2) }
        }
        container.addSubview(photoView)

        statusIcon.wantsLayer = true
        statusIcon.frame = NSRect(x: 12, y: 11, width: 15, height: 15)
        container.addSubview(statusIcon)
        statusLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.frame = NSRect(x: 31, y: 10, width: 110, height: 16)
        container.addSubview(statusLabel)
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        sizeLabel.textColor = NSColor.white.withAlphaComponent(0.62)
        sizeLabel.alignment = .right
        sizeLabel.stringValue = "\(Int(pixelSize.width)) × \(Int(pixelSize.height))"
        sizeLabel.frame = NSRect(x: Self.size.width - 122, y: 10, width: 110, height: 16)
        container.addSubview(sizeLabel)
        setStatus(symbol: "ellipsis.circle", tint: NSColor.white.withAlphaComponent(0.6), text: loc("Copying…", "복사 중…"))

        buildActionBar()

        // 남은 시간: 바닥의 가는 선이 줄어든다. 커서를 올리면 멈춘다.
        progress.backgroundColor = Brand.red.cgColor
        progress.anchorPoint = CGPoint(x: 0, y: 0.5)
        progress.bounds = CGRect(x: 0, y: 0, width: Self.size.width - Self.imageInset * 2 - 6, height: 2)
        progress.position = CGPoint(x: Self.imageInset + 3, y: 4)
        progress.cornerRadius = 1
        progress.opacity = 0
        container.layer?.addSublayer(progress)
    }

    private func buildActionBar() {
        let buttons = [
            HUDIconButton(symbol: "doc.on.doc", tip: loc("Copy again", "다시 복사")) { [weak self] in self?.copyAgain() },
            HUDIconButton(symbol: "pin", tip: loc("Pin to screen", "화면에 고정")) { [weak self] in self?.pin() },
            HUDIconButton(symbol: "pencil.tip.crop.circle", tip: loc("Open in Library to annotate", "라이브러리에서 편집")) { [weak self] in self?.openInLibrary() },
            HUDIconButton(symbol: "folder", tip: loc("Reveal in Finder", "Finder에서 보기")) { [weak self] in self?.reveal() },
            HUDIconButton(symbol: "trash", tip: loc("Move to Trash", "휴지통으로 이동"), destructive: true) { [weak self] in self?.trash() }
        ]
        buttons.forEach { $0.isEnabled = false }
        actionButtons = buttons
        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        actionBar.wantsLayer = true
        actionBar.layer?.backgroundColor = NSColor(white: 0.06, alpha: 0.82).cgColor
        actionBar.layer?.cornerRadius = 18
        actionBar.layer?.borderWidth = 1
        actionBar.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        actionBar.alphaValue = 0
        actionBar.isHidden = true
        actionBar.addSubview(row)
        container.addSubview(actionBar)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: actionBar.topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: actionBar.bottomAnchor, constant: -4),
            actionBar.centerXAnchor.constraint(equalTo: photoView.centerXAnchor),
            actionBar.bottomAnchor.constraint(equalTo: photoView.bottomAnchor, constant: -8)
        ])
    }

    private func setStatus(symbol: String, tint: NSColor, text: String) {
        statusIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold))
        statusIcon.contentTintColor = tint
        statusLabel.stringValue = text
    }

    // MARK: 동작

    private func openInLibrary() {
        if let fileURL { LibraryWindowController.shared.showWindow(selecting: fileURL) }
        else { LibraryWindowController.shared.showWindowSelectingLatest() }
        dismiss()
    }

    private func copyAgain() {
        guard let fileURL, LibraryWindowController.shared.copyImageFile(at: fileURL) else { return }
        actionButtons.first?.confirm()
    }

    private func pin() {
        guard let fileURL else { return }
        LibraryWindowController.shared.pinImageFile(at: fileURL, near: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
        dismiss()
    }

    private func reveal() {
        guard let fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    private func trash() {
        guard let fileURL else { return }
        LibraryWindowController.shared.moveToTrash(fileURL)
        dismiss()
    }

    private func setHovering(_ hovering: Bool) {
        guard !dismissed, self.hovering != hovering else { return }
        self.hovering = hovering
        if hovering {
            cancelScheduledDismiss()
            actionBar.isHidden = false
        } else {
            scheduleDismissIfIdle(after: 1.4)
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.quick
            actionBar.animator().alphaValue = hovering ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.hovering else { return }
                self.actionBar.isHidden = true
            }
        })
        if hovering, let layer = actionBar.layer, !Motion.isReduced {
            layer.add(Motion.spring("transform", from: Motion.centered(scale: 0.85, dy: -6, in: layer), to: CATransform3DIdentity,
                                    duration: 0.3, bounce: 0.35), forKey: "motion.bar")
        }
        photoView.setDimmed(hovering)
    }

    /// 두 손가락으로 오른쪽으로 쓸면 손가락을 따라 움직이다가, 충분히 밀면 치워진다.
    private func handleSwipe(_ phase: ThumbnailPhotoView.SwipePhase) {
        guard !dismissed else { return }
        switch phase {
        case .moved(let delta):
            cancelScheduledDismiss()
            swipe = max(0, swipe + delta)
            panel.setFrameOrigin(CGPoint(x: restingOrigin.x + swipe, y: panel.frame.origin.y))
            panel.alphaValue = max(0.25, 1 - swipe / 260)
        case .ended:
            if swipe > 70 { dismiss(sliding: true); return }
            swipe = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(NSRect(origin: restingOrigin, size: Self.size), display: true)
                panel.animator().alphaValue = 1
            }
            scheduleDismissIfIdle(after: 1.4)
        }
    }

    // MARK: 배치

    private static func huds(on screen: NSScreen?) -> [ThumbnailHUD] {
        liveHUDs.filter { !$0.dismissed && $0.screen?.displayID == screen?.displayID }
    }

    private static func stackIndex(on screen: NSScreen?) -> Int { huds(on: screen).count }

    private static func origin(at index: Int, on screen: NSScreen?) -> CGPoint {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // 화면을 넘칠 만큼 쌓이면 맨 위 자리에서 겹친다.
        let capacity = max(1, Int((visible.height - margin) / (size.height + gap)))
        let slot = min(index, capacity - 1)
        return CGPoint(x: visible.maxX - size.width - margin,
                       y: visible.minY + margin + CGFloat(slot) * (size.height + gap))
    }

    private var restingOrigin: CGPoint {
        Self.origin(at: Self.huds(on: screen).firstIndex { $0 === self } ?? 0, on: screen)
    }

    /// 아래 HUD가 사라지면 남은 것들이 빈자리로 내려온다.
    private static func reflow(on screen: NSScreen?) {
        for hud in huds(on: screen) where hud.panel.frame.origin != hud.restingOrigin && hud.swipe == 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.isReduced ? 0 : 0.28
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                hud.panel.animator().setFrame(NSRect(origin: hud.restingOrigin, size: size), display: true)
            }
        }
    }

    // MARK: 등장·퇴장

    private func present(flight: CGImage?, sourceRect: CGRect?) {
        panel.orderFrontRegardless()
        if let flight, let sourceRect, let screen, !Motion.isReduced {
            photoView.setPhotoHidden(true)
            Motion.popIn(container, scale: 0.94, dy: -10)
            let landing = photoView.photoFrame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
            CaptureFlight.run(image: flight, from: sourceRect, to: landing, on: screen) { [weak self] in
                self?.photoView.setPhotoHidden(false)
            }
        } else {
            Motion.popIn(container, scale: 0.9, dy: -14)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.panel.invalidateShadow() }
    }

    private func scheduleDismissIfIdle(after delay: TimeInterval) {
        guard delivered, !hovering, !dragging, !dismissed else { return }
        cancelScheduledDismiss()
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        let countdown = CABasicAnimation(keyPath: "transform.scale.x")
        countdown.fromValue = 1
        countdown.toValue = 0
        countdown.duration = delay
        countdown.fillMode = .forwards
        countdown.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progress.opacity = 0.9
        progress.add(countdown, forKey: "countdown")
        CATransaction.commit()
    }

    private func cancelScheduledDismiss() {
        dismissWork?.cancel()
        dismissWork = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progress.opacity = 0
        progress.removeAnimation(forKey: "countdown")
        CATransaction.commit()
    }

    func dismiss(sliding: Bool = false) {
        guard !dismissed else { return }
        dismissed = true
        cancelScheduledDismiss()
        panel.ignoresMouseEvents = true
        Self.reflow(on: screen)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            if !Motion.isReduced {
                panel.animator().setFrame(panel.frame.offsetBy(dx: sliding ? 140 : 24, dy: 0), display: true)
            }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.panel.contentView = nil
                self.panel.close()
                ThumbnailHUD.liveHUDs.removeAll { $0 === self }
            }
        })
    }

    #if DEBUG
    var debugWindow: NSWindow { panel }
    func debugSetHovering(_ hovering: Bool) { setHovering(hovering) }
    static var debugLiveCount: Int { liveHUDs.count }
    #endif
}

/// HUD 안의 그림. 클릭·파일 끌어내기·쓸기를 구분한다.
private final class ThumbnailPhotoView: NSView, NSDraggingSource {
    enum SwipePhase { case moved(CGFloat), ended }

    var onClick: (() -> Void)?
    var onSwipe: ((SwipePhase) -> Void)?
    /// 끌기 시작할 때 넘길 파일(주석 반영본). 아직 저장 전이면 nil.
    var fileProvider: (() -> URL?)?
    /// (끄는 중인지, 어딘가에 놓였는지)
    var onDragStateChanged: ((Bool, Bool) -> Void)?

    private let image: NSImage
    private let photo = CALayer()
    private let dim = CALayer()
    private var downEvent: NSEvent?
    private var swiping = false

    /// 그림이 실제로 놓이는 사각형(부모 좌표). 비율을 지켜 가운데에 맞춘다.
    var photoFrame: CGRect { fitted.offsetBy(dx: frame.minX, dy: frame.minY) }

    private var fitted: CGRect {
        guard image.size.width > 0, image.size.height > 0 else { return bounds }
        // 아주 작은 캡처를 흐릿하게 키우지 않는다(최대 2배).
        let ratio = min(bounds.width / image.size.width, bounds.height / image.size.height, 2)
        let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    init(image: NSImage, frame: CGRect) {
        self.image = image
        super.init(frame: frame)
        wantsLayer = true
        for item in [photo, dim] {
            item.frame = fitted
            item.cornerRadius = Brand.innerCornerRadius
            item.cornerCurve = .continuous
            item.masksToBounds = true
            layer?.addSublayer(item)
        }
        photo.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        photo.contentsGravity = .resize
        photo.minificationFilter = .trilinear
        photo.borderWidth = 1
        photo.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        dim.opacity = 0
        toolTip = loc("Click to open · drag to attach the file · swipe right to dismiss",
                      "클릭하면 라이브러리 · 끌면 파일 첨부 · 오른쪽으로 쓸면 닫기")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(loc("Open capture in Library", "캡처를 라이브러리에서 열기"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    func setPhotoHidden(_ hidden: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        photo.opacity = hidden ? 0 : 1
        CATransaction.commit()
    }

    func setDimmed(_ dimmed: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.quick)
        dim.opacity = dimmed ? 1 : 0
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) { downEvent = event }

    override func mouseDragged(with event: NSEvent) {
        guard let down = downEvent,
              hypot(event.locationInWindow.x - down.locationInWindow.x, event.locationInWindow.y - down.locationInWindow.y) > 4,
              let url = fileProvider?() else { return }
        downEvent = nil
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(fitted, contents: image)
        onDragStateChanged?(true, false)
        beginDraggingSession(with: [item], event: down, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard downEvent != nil else { return }
        downEvent = nil
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragStateChanged?(false, !operation.isEmpty)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return }
        if event.phase == .began { swiping = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY) }
        guard swiping else { return }
        if event.phase == .ended || event.phase == .cancelled {
            swiping = false
            onSwipe?(.ended)
        } else {
            // "자연스러운 스크롤"을 끄면 부호가 반대로 온다 → 설정과 무관하게 손가락 방향을 따른다.
            onSwipe?(.moved(event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX))
        }
    }
}
