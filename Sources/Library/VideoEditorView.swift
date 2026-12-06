import AppKit
import AVFoundation
import AVKit

@MainActor
final class VideoEditorView: NSView {
    var onOutputCreated: ((URL) -> Void)?
    var onToast: ((String) -> Void)?

    private let playerView = AVPlayerView()
    private let timelineView = TrimTimelineView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let startLabel = NSTextField(labelWithString: "00:00.0")
    private let endLabel = NSTextField(labelWithString: "00:00.0")
    private let playButton = NSButton(image: NSImage(systemSymbolName: "play.fill", accessibilityDescription: loc("Play", "재생")) ?? NSImage(),
                                      target: nil,
                                      action: nil)
    private let backButton = NSButton(image: NSImage(systemSymbolName: "gobackward.5", accessibilityDescription: loc("Back 5 seconds", "5초 뒤로")) ?? NSImage(),
                                      target: nil,
                                      action: nil)
    private let forwardButton = NSButton(image: NSImage(systemSymbolName: "goforward.5", accessibilityDescription: loc("Forward 5 seconds", "5초 앞으로")) ?? NSImage(),
                                         target: nil,
                                         action: nil)
    private let setStartButton = NSButton(title: loc("Set Start", "시작점"), target: nil, action: nil)
    private let setEndButton = NSButton(title: loc("Set End", "끝점"), target: nil, action: nil)
    private let exportButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let resetButton = NSButton(title: loc("Reset Range", "구간 초기화"), target: nil, action: nil)
    private let speedTitleLabel = NSTextField(labelWithString: loc("Export Speed", "내보내기 배속"))
    private let speedSlider = NSSlider(value: 0, minValue: 0, maxValue: Double(VideoExportService.speedSteps.count - 1),
                                       target: nil, action: nil)
    private let speedValueLabel = NSTextField(labelWithString: "1×")
    private var mp4ExportItem: NSMenuItem?
    private var gifExportItems: [(item: NSMenuItem, frames: Int)] = []

    private var loadTask: Task<Void, Never>?
    private var representedURL: URL?
    private var duration: Double = 0
    private var isBusy = false
    private var timeObserver: Any?
    private var isShowingPauseIcon: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        build()
    }

    func load(url: URL) {
        stop()
        representedURL = url
        setBusy(true, message: loc("Loading video…", "영상 불러오는 중…"))
        loadTask = Task { [weak self] in
            do {
                let time = try await AVURLAsset(url: url).load(.duration)
                guard let self, !Task.isCancelled, self.representedURL == url else { return }
                self.duration = time.seconds.isFinite ? max(0, time.seconds) : 0
                self.timelineView.configure(duration: self.duration)
                self.playerView.player = AVPlayer(url: url)
                self.installTimeObserver()
                self.resetRange()
                self.setBusy(false, message: "")
                self.updatePlayButton()
                self.playerView.player?.play()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.setBusy(false, message: "")
                self.onToast?(error.localizedDescription)
            }
        }
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        removeTimeObserver()
        playerView.player?.pause()
        playerView.player = nil
        representedURL = nil
        duration = 0
        isShowingPauseIcon = nil
    }

    func togglePlayback() {
        togglePlay()
    }

    func stepBackward() {
        guard !isBusy else { return }
        skipBackward()
    }

    func stepForward() {
        guard !isBusy else { return }
        skipForward()
    }

    func markStart() {
        guard !isBusy else { return }
        setCurrentAsStart()
    }

    func markEnd() {
        guard !isBusy else { return }
        setCurrentAsEnd()
    }

    private func build() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor

        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
        playerView.translatesAutoresizingMaskIntoConstraints = false

        timelineView.translatesAutoresizingMaskIntoConstraints = false
        timelineView.onRangeChanged = { [weak self] in self?.updateLabels() }
        timelineView.onSeekRequested = { [weak self] seconds in self?.seek(to: seconds) }

        for label in [startLabel, endLabel] {
            label.textColor = .secondaryLabelColor
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.alignment = .center
            label.widthAnchor.constraint(equalToConstant: 54).isActive = true
        }
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in [playButton, backButton, forwardButton, setStartButton, setEndButton, resetButton] {
            button.bezelStyle = .rounded
            button.controlSize = .regular
            button.target = self
        }
        setStartButton.toolTip = loc("Use the current position as the range start (I)", "현재 재생 위치를 구간 시작으로 (I)")
        setEndButton.toolTip = loc("Use the current position as the range end (O)", "현재 재생 위치를 구간 끝으로 (O)")
        resetButton.toolTip = loc("Reset the range to the full video", "선택 구간을 전체로 되돌림")
        backButton.toolTip = loc("Back 5 seconds (←)", "5초 뒤로 (←)")
        forwardButton.toolTip = loc("Forward 5 seconds (→)", "5초 앞으로 (→)")
        playButton.toolTip = loc("Play/Pause (Space)", "재생/일시정지 (Space)")

        // 내보내기 세 가지를 풀다운 메뉴 하나로 — "GIF 30"처럼 뜻 모를 버튼을 없앤다.
        exportButton.bezelStyle = .rounded
        exportButton.controlSize = .regular
        exportButton.addItem(withTitle: loc("Export", "내보내기"))
        exportButton.item(at: 0)?.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        let exportItems: [(Selector, Int?)] = [(#selector(exportTrimmedMP4), nil), (#selector(exportGIF30), 30), (#selector(exportGIF45), 45)]
        for (action, frames) in exportItems {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            item.target = self
            exportButton.menu?.addItem(item)
            if let frames { gifExportItems.append((item, frames)) } else { mp4ExportItem = item }
        }

        // 배속은 내보내기에만 적용된다. 눈금에만 멈춰 1.5·2·4·8·16배 외의 값이 나오지 않게 한다.
        speedTitleLabel.textColor = .secondaryLabelColor
        speedTitleLabel.font = .systemFont(ofSize: 11)
        speedSlider.numberOfTickMarks = VideoExportService.speedSteps.count
        speedSlider.allowsTickMarkValuesOnly = true
        speedSlider.controlSize = .small
        speedSlider.target = self
        speedSlider.action = #selector(speedChanged)
        speedSlider.toolTip = loc("Speed applied to MP4 and GIF exports", "MP4·GIF 내보내기에 적용할 배속")
        speedSlider.widthAnchor.constraint(equalToConstant: 140).isActive = true
        speedValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        speedValueLabel.alignment = .right
        speedValueLabel.widthAnchor.constraint(equalToConstant: 34).isActive = true
        updateExportTitles()
        playButton.bezelStyle = .texturedRounded
        playButton.controlSize = .large
        playButton.widthAnchor.constraint(equalToConstant: 44).isActive = true
        playButton.heightAnchor.constraint(equalToConstant: 34).isActive = true

        playButton.action = #selector(togglePlay)
        backButton.action = #selector(skipBackward)
        forwardButton.action = #selector(skipForward)
        setStartButton.action = #selector(setCurrentAsStart)
        setEndButton.action = #selector(setCurrentAsEnd)
        resetButton.action = #selector(resetRangeAction)

        let panel = NSVisualEffectView()
        panel.material = .hudWindow
        panel.state = .active
        panel.blendingMode = .behindWindow
        panel.wantsLayer = true
        panel.layer?.cornerRadius = Brand.cornerRadius
        panel.layer?.masksToBounds = true
        panel.translatesAutoresizingMaskIntoConstraints = false

        let timelineRow = NSStackView(views: [startLabel, timelineView, endLabel])
        timelineRow.orientation = .horizontal
        timelineRow.alignment = .centerY
        timelineRow.spacing = 8
        timelineRow.translatesAutoresizingMaskIntoConstraints = false

        let transportRow = NSStackView(views: [
            setStartButton,
            backButton,
            playButton,
            forwardButton,
            setEndButton,
            NSView(),
            resetButton,
            exportButton
        ])
        transportRow.orientation = .horizontal
        transportRow.alignment = .centerY
        transportRow.spacing = 8
        transportRow.translatesAutoresizingMaskIntoConstraints = false
        transportRow.setHuggingPriority(.defaultLow, for: .horizontal)

        let statusRow = NSStackView(views: [statusLabel, NSView(), speedTitleLabel, speedSlider, speedValueLabel])
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        let content = NSStackView(views: [timelineRow, transportRow, statusRow])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 10, right: 14)
        content.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(content)

        addSubview(playerView)
        addSubview(panel)

        NSLayoutConstraint.activate([
            playerView.topAnchor.constraint(equalTo: topAnchor),
            playerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: trailingAnchor),
            playerView.bottomAnchor.constraint(equalTo: panel.topAnchor, constant: -12),

            panel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            panel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            panel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
            panel.heightAnchor.constraint(equalToConstant: 126),

            content.topAnchor.constraint(equalTo: panel.topAnchor),
            content.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: panel.bottomAnchor),

            timelineRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            timelineRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            timelineView.heightAnchor.constraint(equalToConstant: 30),

            transportRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            transportRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            statusRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            statusRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14)
        ])
    }

    @objc private func togglePlay() {
        guard let player = playerView.player else { return }
        if player.rate == 0 {
            if duration > 0, currentPlaybackSeconds() >= max(0, duration - 0.05) {
                seek(to: timelineView.startTime)
            }
            player.play()
        } else {
            player.pause()
        }
        updatePlayButton()
    }

    @objc private func skipBackward() {
        seek(to: currentPlaybackSeconds() - 5)
    }

    @objc private func skipForward() {
        seek(to: currentPlaybackSeconds() + 5)
    }

    @objc private func setCurrentAsStart() {
        timelineView.setStart(currentPlaybackSeconds())
        seek(to: timelineView.startTime)
        updateLabels()
    }

    @objc private func setCurrentAsEnd() {
        timelineView.setEnd(currentPlaybackSeconds())
        seek(to: timelineView.endTime)
        updateLabels()
    }

    @objc private func resetRangeAction() {
        resetRange()
    }

    @objc private func speedChanged() {
        updateExportTitles()
        updateLabels()
    }

    private var exportSpeed: Double {
        let steps = VideoExportService.speedSteps
        return steps[min(max(Int(speedSlider.doubleValue.rounded()), 0), steps.count - 1)]
    }

    /// 배속을 고르면 메뉴 항목에도 "· 2×"처럼 붙여 무엇이 나갈지 바로 보이게 한다.
    private func updateExportTitles() {
        let speed = exportSpeed
        let tag = speed > 1 ? " · " + VideoExportService.speedLabel(speed) : ""
        speedValueLabel.stringValue = VideoExportService.speedLabel(speed)
        mp4ExportItem?.title = loc("Save Range as MP4", "선택 구간을 MP4로 저장") + tag
        for (item, frames) in gifExportItems {
            item.title = frames == 30
                ? loc("Save Range as GIF · Light (30 frames)", "선택 구간을 GIF로 · 가볍게 (30프레임)") + tag
                : loc("Save Range as GIF · Smooth (45 frames)", "선택 구간을 GIF로 · 부드럽게 (45프레임)") + tag
        }
    }

    @objc private func exportTrimmedMP4() {
        guard let url = representedURL, !isBusy else { return }
        let range = selectedRange()
        let speed = exportSpeed
        // 1×는 자르기만 하므로 구간이 전체면 내보낼 의미가 없다. 배속은 전체 영상도 내보낼 수 있다.
        let isWholeVideo = range.duration.seconds >= max(duration - 0.05, 0)
        guard range.duration.seconds > 0.05, speed > 1 || !isWholeVideo else {
            onToast?(loc("Set the start and end points first", "시작점과 끝점을 먼저 지정하세요"))
            return
        }
        if speed > 1 {
            let label = VideoExportService.speedLabel(speed)
            setBusy(true, message: loc("Saving range as MP4 at \(label)...", "선택 구간 \(label) MP4 저장 중..."))
            VideoExportService.trimmedMP4(source: url, timeRange: range, speed: speed) { [weak self] result in
                self?.handleExport(result, successMessage: loc("Range saved as MP4 at \(label)", "선택 구간 \(label) MP4 저장됨"))
            }
        } else {
            setBusy(true, message: loc("Saving range as MP4...", "선택 구간 MP4 저장 중..."))
            VideoExportService.trimmedMP4(source: url, timeRange: range) { [weak self] result in
                self?.handleExport(result, successMessage: loc("Range saved as MP4", "선택 구간 MP4 저장됨"))
            }
        }
    }

    @objc private func exportGIF30() {
        exportGIF(frameCount: 30)
    }

    @objc private func exportGIF45() {
        exportGIF(frameCount: 45)
    }

    private func exportGIF(frameCount: Int) {
        guard let url = representedURL, !isBusy else { return }
        let speed = exportSpeed
        let tag = speed > 1 ? " · " + VideoExportService.speedLabel(speed) : ""
        setBusy(true, message: loc("Exporting GIF (\(frameCount) frames\(tag))...", "GIF \(frameCount)프레임\(tag) 내보내는 중..."))
        VideoExportService.gif(source: url, timeRange: selectedRange(), frameCount: frameCount, speed: speed) { [weak self] result in
            self?.handleExport(result, successMessage: loc("GIF saved (\(frameCount) frames\(tag))", "GIF \(frameCount)프레임\(tag) 저장됨"))
        }
    }

    private func handleExport(_ result: Result<URL, Error>, successMessage: String) {
        setBusy(false, message: "")
        switch result {
        case .success(let url):
            onToast?(successMessage)
            onOutputCreated?(url)
        case .failure(let error):
            onToast?(error.localizedDescription)
        }
    }

    private func resetRange() {
        timelineView.setRange(start: 0, end: duration)
        seek(to: 0)
        updateLabels()
    }

    private func selectedRange() -> CMTimeRange {
        CMTimeRange(start: CMTime(seconds: timelineView.startTime, preferredTimescale: 600),
                    end: CMTime(seconds: timelineView.endTime, preferredTimescale: 600))
    }

    private func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), duration)
        playerView.player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        timelineView.currentTime = clamped
    }

    private func currentPlaybackSeconds() -> Double {
        guard let seconds = playerView.player?.currentTime().seconds, seconds.isFinite else { return 0 }
        return min(max(0, seconds), duration)
    }

    private func updateLabels() {
        startLabel.stringValue = formatTime(timelineView.startTime)
        endLabel.stringValue = formatTime(timelineView.endTime)
        let range = selectedRange()
        var status = loc("Range \(formatTime(range.duration.seconds)) / total \(formatTime(duration))", "선택 구간 \(formatTime(range.duration.seconds)) / 전체 \(formatTime(duration))")
        let speed = exportSpeed
        if speed > 1 {
            status += loc(" → \(formatTime(range.duration.seconds / speed)) at \(VideoExportService.speedLabel(speed))",
                          " → \(VideoExportService.speedLabel(speed)) \(formatTime(range.duration.seconds / speed))")
        }
        statusLabel.stringValue = status
    }

    private func setBusy(_ busy: Bool, message: String) {
        isBusy = busy
        [setStartButton, setEndButton, resetButton, playButton, backButton, forwardButton].forEach { $0.isEnabled = !busy }
        exportButton.isEnabled = !busy
        speedSlider.isEnabled = !busy
        timelineView.isEnabled = !busy
        if busy {
            statusLabel.stringValue = message
        } else {
            updateLabels()
        }
    }

    private func installTimeObserver() {
        guard let player = playerView.player else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
                                                      queue: .main) { [weak self] time in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.timelineView.currentTime = min(max(0, time.seconds), self.duration)
                self.updatePlayButton()
            }
        }
    }

    private func removeTimeObserver() {
        if let timeObserver, let player = playerView.player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    private func updatePlayButton() {
        let isPlaying = (playerView.player?.rate ?? 0) != 0
        guard isShowingPauseIcon != isPlaying else { return }
        isShowingPauseIcon = isPlaying
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        playButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "00:00.0" }
        let whole = Int(seconds)
        let minutes = whole / 60
        let secs = whole % 60
        let tenths = Int((seconds - Double(whole)) * 10)
        return String(format: "%02d:%02d.%d", minutes, secs, tenths)
    }


}

private final class TrimTimelineView: NSView {
    var onRangeChanged: (() -> Void)?
    var onSeekRequested: ((Double) -> Void)?
    var startTime: Double = 0
    var endTime: Double = 0
    var currentTime: Double = 0 {
        didSet { needsDisplay = true }
    }
    var isEnabled = true {
        didSet { needsDisplay = true }
    }

    private var duration: Double = 0
    private var activeHandle: Handle?
    private enum Handle { case start, end, playhead }

    override var acceptsFirstResponder: Bool { true }

    func configure(duration: Double) {
        self.duration = max(0, duration)
        setRange(start: 0, end: duration)
    }

    func setRange(start: Double, end: Double) {
        startTime = clamp(start)
        endTime = max(startTime, clamp(end))
        currentTime = clamp(currentTime)
        onRangeChanged?()
        needsDisplay = true
    }

    func setStart(_ seconds: Double) {
        startTime = min(clamp(seconds), max(0, endTime - minimumGap))
        onRangeChanged?()
        needsDisplay = true
    }

    func setEnd(_ seconds: Double) {
        endTime = max(clamp(seconds), min(duration, startTime + minimumGap))
        onRangeChanged?()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, duration > 0 else { return }
        window?.makeFirstResponder(self)
        let x = convert(event.locationInWindow, from: nil).x
        activeHandle = nearestHandle(to: x)
        update(handle: activeHandle, x: x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, let activeHandle else { return }
        update(handle: activeHandle, x: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        activeHandle = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let track = trackRect
        NSColor.controlBackgroundColor.setFill()
        rounded(track, radius: 5).fill()

        let selected = CGRect(x: x(for: startTime),
                              y: track.minY,
                              width: max(2, x(for: endTime) - x(for: startTime)),
                              height: track.height)
        NSColor.systemBlue.withAlphaComponent(isEnabled ? 0.34 : 0.14).setFill()
        rounded(selected, radius: 5).fill()

        drawTickMarks(in: track)
        drawHandle(x: x(for: startTime), color: .systemGreen, label: loc("Start", "시작"))
        drawHandle(x: x(for: endTime), color: .systemRed, label: loc("End", "끝"))
        drawPlayhead(x: x(for: currentTime))
    }

    private func drawTickMarks(in track: CGRect) {
        guard duration > 0 else { return }
        NSColor.separatorColor.withAlphaComponent(0.8).setStroke()
        let path = NSBezierPath()
        let count = 8
        for index in 0...count {
            let x = track.minX + track.width * CGFloat(index) / CGFloat(count)
            path.move(to: CGPoint(x: x, y: track.minY + 4))
            path.line(to: CGPoint(x: x, y: track.maxY - 4))
        }
        path.lineWidth = 1
        path.stroke()
    }

    private func drawHandle(x: CGFloat, color: NSColor, label: String) {
        let rect = CGRect(x: x - 5, y: trackRect.minY - 5, width: 10, height: trackRect.height + 10)
        color.setFill()
        rounded(rect, radius: 3).fill()
        NSColor.white.withAlphaComponent(0.95).setFill()
        CGRect(x: x - 1, y: rect.minY + 4, width: 2, height: rect.height - 8).fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9, weight: .bold),
            .foregroundColor: color
        ]
        let size = label.size(withAttributes: attrs)
        label.draw(at: CGPoint(x: x - size.width / 2, y: rect.minY - 13), withAttributes: attrs)
    }

    private func drawPlayhead(x: CGFloat) {
        NSColor.labelColor.withAlphaComponent(0.85).setStroke()
        let path = NSBezierPath()
        path.move(to: CGPoint(x: x, y: trackRect.minY - 7))
        path.line(to: CGPoint(x: x, y: trackRect.maxY + 7))
        path.lineWidth = 1.5
        path.stroke()
    }

    private func rounded(_ rect: CGRect, radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }

    private func nearestHandle(to x: CGFloat) -> Handle {
        let positions: [(Handle, CGFloat)] = [(.start, self.x(for: startTime)),
                                              (.end, self.x(for: endTime)),
                                              (.playhead, self.x(for: currentTime))]
        return positions.min { abs($0.1 - x) < abs($1.1 - x) }?.0 ?? .playhead
    }

    private func update(handle: Handle?, x: CGFloat) {
        let time = time(for: x)
        switch handle {
        case .start:
            setStart(time)
            currentTime = startTime
            onSeekRequested?(startTime)
        case .end:
            setEnd(time)
            currentTime = endTime
            onSeekRequested?(endTime)
        case .playhead, .none:
            currentTime = clamp(time)
            onSeekRequested?(currentTime)
        }
    }

    private var trackRect: CGRect {
        bounds.insetBy(dx: 10, dy: 10)
    }

    private var minimumGap: Double {
        min(0.1, max(duration, 0) / 10)
    }

    private func x(for seconds: Double) -> CGFloat {
        let track = trackRect
        guard duration > 0 else { return track.minX }
        return track.minX + track.width * CGFloat(clamp(seconds) / duration)
    }

    private func time(for x: CGFloat) -> Double {
        let track = trackRect
        guard duration > 0, track.width > 0 else { return 0 }
        let progress = min(max(0, (x - track.minX) / track.width), 1)
        return Double(progress) * duration
    }

    private func clamp(_ seconds: Double) -> Double {
        min(max(0, seconds.isFinite ? seconds : 0), duration)
    }
}
