import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import WebKit

/// 캡처 라이브러리 편집/뷰어 창.
/// 레이아웃: 네이티브 통합 툴바 + 접히는 사이드바(날짜별 썸네일) + 큰 미리보기.
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout,
                                     NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation, NSMenuDelegate {
    static let shared = LibraryWindowController()

    private var window: NSWindow?
    private var splitViewController: NSSplitViewController?
    private let collectionView = ThumbnailCollectionView()
    private let previewScroll = ZoomableScrollView()
    private let editorView = EditorImageView()
    private let videoEditorView = VideoEditorView()
    /// GIF를 열 때만 지연 생성하고 닫히거나 다른 항목으로 바뀌면 해제해 WebKit 상주 메모리를 없앤다.
    private var animatedImageView: WKWebView?
    private weak var previewContainer: NSView?
    private let emptyState = NSStackView()
    private let emptyHintLabel = NSTextField(wrappingLabelWithString: "")
    private let cropDoneButton = NSButton(title: loc("Done", "완료"), target: nil, action: nil)
    private let cropCancelButton = NSButton(title: loc("Cancel", "취소"), target: nil, action: nil)
    private let zoomButton = NSButton(title: "100%", target: nil, action: nil)
    private let zoomBadge = NSGlassEffectView()
    /// 창 제목 대신 캔버스 왼쪽 아래에 항목 정보를 보여 준다(툴바 자리를 도구와 파일 동작에 내준다).
    private let infoBadge = NSGlassEffectView()
    private let infoLabel = NSTextField(labelWithString: "")
    private let colorWell = NSColorWell()
    private let widthSlider = NSSlider()
    private let widthLabel = NSTextField(labelWithString: "")
    private lazy var editToolControl = NSSegmentedControl(labels: [], trackingMode: .selectOne,
                                                          target: self, action: #selector(editToolChanged(_:)))
    private lazy var annotateToolControl = NSSegmentedControl(labels: [], trackingMode: .selectOne,
                                                              target: self, action: #selector(annotateToolChanged(_:)))

    // 편집 도구 (세그먼트 인덱스 → 도구). 두 그룹으로 나눠 "이미지를 자르는 것"과 "위에 그리는 것"을 구분한다.
    private let editTools: [EditorImageView.Tool] = [.none, .crop, .cutHorizontal, .cutVertical]
    private let annotateTools: [EditorImageView.Tool] = [.pen, .number, .text, .callout, .arrow, .rectangle, .ellipse, .mosaic]

    /// 날짜별 섹션(오늘 / 어제 / 최근 7일 / 이전).
    private struct Section {
        let title: String
        let items: [LibraryItem]
    }
    private var sections: [Section] = []
    private var styleControls: NSView?
    /// »(더보기) 메뉴 안에 들어가는 스타일 컨트롤 사본. 툴바 것과 값을 서로 맞춘다.
    private let menuColorWell = NSColorWell()
    private let menuWidthSlider = NSSlider()
    private let menuWidthLabel = NSTextField(labelWithString: "")
    private var menuStyleView: NSView?
    private static let toolShortcuts: [String: EditorImageView.Tool] = [
        "v": .none, "c": .crop, "p": .pen, "n": .number, "t": .text, "b": .callout,
        "a": .arrow, "r": .rectangle, "o": .ellipse, "m": .mosaic
    ]
    private var selectedItem: LibraryItem?
    /// 창을 닫아 메모리를 비운 뒤 다시 열 때 직전 항목으로 복원하기 위한 기억.
    private var lastSelectedURL: URL?
    private var totalItemCount = 0
    private var keyMonitor: Any?
    private var boundsObserver: Any?

    /// 캡처 세션 동안 라이브러리 창을 잠시 숨겼는지. 복원 여부 판단에 쓴다.
    private var hiddenForCapture = false

    /// 다음 목록 반영 시 (이전 선택 대신) 가장 최신 항목을 선택할지.
    /// 캡처 직후 새로 저장된 항목을 자동으로 보여주기 위한 1회성 플래그.
    private var selectLatestPending = false

    private let itemIdentifier = NSUserInterfaceItemIdentifier("ThumbnailItem")
    private let headerIdentifier = NSUserInterfaceItemIdentifier("ThumbnailSectionHeader")

    private enum ToolbarID {
        static let editTools = NSToolbarItem.Identifier("editTools")
        static let annotateTools = NSToolbarItem.Identifier("annotateTools")
        static let style = NSToolbarItem.Identifier("style")
        static let undo = NSToolbarItem.Identifier("undo")
        static let redo = NSToolbarItem.Identifier("redo")
        static let copy = NSToolbarItem.Identifier("copy")
        static let save = NSToolbarItem.Identifier("save")
        static let reveal = NSToolbarItem.Identifier("reveal")
        static let delete = NSToolbarItem.Identifier("delete")
    }

    /// 캡처 직후 호출: 창을 (숨겨져 있었다면 다시) 띄우고, 방금 저장된 최신 항목을 선택해 보여준다.
    private var requestedSelection: URL?
    private weak var toast: NSView?
    private var lastSidebarWidth: CGFloat = 0
    private var previewGeneration = 0

    func showWindow(selecting url: URL) {
        requestedSelection = url
        selectLatestPending = false
        showWindow()
    }

    func discardUnsavedPreview() {
        previewGeneration += 1
        requestedSelection = selectedItem?.url     // 같은 항목을 디스크 상태로 다시 연다
        editorView.image = nil
        selectedItem = nil
        reload()
    }

    /// 보류 쓰기를 다른 폴더의 복구본으로 옮긴 항목을 보고 있었다면, 디스크 상태로 다시 연다.
    func reloadPreviewFromDisk(for urls: [URL]) {
        guard let url = selectedItem?.url, urls.contains(url) else { return }
        discardUnsavedPreview()
    }

    func flushPendingEdits() {
        editorView.flushPendingAnnotationChanges()
    }

    func showWindowSelectingLatest() {
        selectLatestPending = true
        showWindow()
    }

    func showWindow() {
        if window == nil { buildWindow() }
        installKeyMonitorIfNeeded()
        NotificationCenter.default.removeObserver(self, name: .libraryDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload),
                                               name: .libraryDidChange, object: nil)
        reload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    /// 캡처 세션 진입 시 호출: 라이브러리 창이 스틸 캡처에 함께 찍히지 않도록 잠시 숨긴다.
    /// (열려 있던 경우에만 숨기고, 그 사실을 기억해 두었다가 세션 종료 후 되돌린다.)
    func hideForCapture() {
        guard let window, window.isVisible else { hiddenForCapture = false; return }
        hiddenForCapture = true
        window.orderOut(nil)
    }

    /// 캡처 세션 종료 후 호출: 진입 전에 열려 있던 라이브러리 창을 원래대로 되돌린다.
    func restoreAfterCapture() {
        guard hiddenForCapture, let window else { return }
        hiddenForCapture = false
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// ⌘ 단축키(되돌리기/복사/줌)를 라이브러리 창에서 확실히 가로채는 로컬 모니터.
    /// performKeyEquivalent가 스크롤뷰 계층에서 누락되는 경우를 우회한다.
    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, window.isVisible, window.isKeyWindow else { return event }
            let significantFlags = event.modifierFlags.intersection([.command, .option, .control])
            if significantFlags.isEmpty, self.videoEditorView.isHidden == false, !(window.firstResponder is NSTextView) {
                switch event.keyCode {
                case 49: self.videoEditorView.togglePlayback(); return nil       // Space
                case 123: self.videoEditorView.stepBackward(); return nil        // ←
                case 124: self.videoEditorView.stepForward(); return nil         // →
                default: break
                }
                if !event.modifierFlags.contains(.shift) {
                    switch event.shortcutLetter {
                    case "i": self.videoEditorView.markStart(); return nil
                    case "o": self.videoEditorView.markEnd(); return nil
                    default: break
                    }
                }
            }
            // 썸네일 목록에 포커스가 있을 때 ⌫ → 휴지통으로. (에디터 포커스면 주석 삭제가 우선)
            if (event.keyCode == 51 || event.keyCode == 117), significantFlags.isEmpty,
               window.firstResponder === self.collectionView {
                self.deleteSelected()
                return nil
            }
            // 도구 단축키 (텍스트 입력 중이 아닐 때): V 선택 · C 크롭 · N 번호 · T 텍스트 · B 말풍선 · A 화살표 · R 사각형 · O 원 · M 모자이크
            if significantFlags.isEmpty, !event.modifierFlags.contains(.shift),
               !(window.firstResponder is NSTextView), self.selectedItem?.kind == .image,
               let key = event.shortcutLetter,
               let tool = Self.toolShortcuts[key] {
                self.editorView.tool = tool
                window.makeFirstResponder(self.editorView)
                return nil
            }
            guard event.modifierFlags.contains(.command) else { return event }
            let key = event.shortcutLetter
            // 텍스트 입력 중(필드 편집기가 first responder)에는 되돌리기·복사 등을 텍스트 시스템에 맡긴다.
            if window.firstResponder is NSText, let key, EditorImageView.textEditingKeys.contains(key) { return event }
            switch key {
            case "z":
                if event.modifierFlags.contains(.shift) { self.editorView.redo() } else { self.editorView.undo() }
                return nil
            case "c": self.editorView.copyToClipboard(); return nil
            case "v":
                // ⌘V: 편집기에 포커스가 있고 클립보드에 이미지가 있으면 오브제로 얹는다. 아니면 기존 흐름 그대로.
                guard !event.modifierFlags.contains(.shift), window.firstResponder === self.editorView,
                      self.selectedItem?.kind == .image, self.editorView.pasteImage() else { return event }
                return nil
            case "=", "+": self.previewScroll.zoomBy(1.25); return nil
            case "-", "_": self.previewScroll.zoomBy(0.8); return nil
            case "0": self.previewScroll.zoomToFit(); return nil
            default: return event
            }
        }
    }

    // MARK: 구성
    private func buildWindow() {
        let contentRect = NSRect(x: 0, y: 0, width: 1180, height: 740)
        let window = NSWindow(contentRect: contentRect,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = loc("Library", "라이브러리")
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 760, height: 460)

        let sidebar = buildSidebar()
        let preview = buildPreview()

        let split = NSSplitViewController()
        #if DEBUG
        // 스냅샷 검토용 크기가 실제 사용자의 창·사이드바 배치로 저장되지 않게 한다.
        let savesFrame = UserDefaults.standard.string(forKey: "SnapshotLibraryTo") == nil
        #else
        let savesFrame = true
        #endif
        if savesFrame { split.splitView.autosaveName = "LibrarySplitV1" }
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: ContainerViewController(view: sidebar))
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 400
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        let previewItem = NSSplitViewItem(viewController: ContainerViewController(view: preview))
        previewItem.minimumThickness = 420
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(previewItem)
        split.view.frame = contentRect
        splitViewController = split
        window.contentViewController = split

        let toolbar = NSToolbar(identifier: "LibraryToolbarV1")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel          // 아이콘+텍스트 고정
        toolbar.allowsUserCustomization = false
        if #available(macOS 15.0, *) { toolbar.allowsDisplayModeCustomization = false }
        window.toolbar = toolbar

        window.setFrame(contentRect, display: false)
        window.center()
        if savesFrame { window.setFrameAutosaveName("LibraryWindowV3") }
        self.window = window
        NotificationCenter.default.addObserver(self, selector: #selector(refreshEmptyHint),
                                               name: .hotkeyChanged, object: nil)
        NotificationCenter.default.removeObserver(self, name: .appLanguageDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged),
                                               name: .appLanguageDidChange, object: nil)
        syncToolControl(to: editorView.tool)
    }

    /// 언어가 바뀌면 창을 허물고 새 언어로 다시 짓는다. 열려 있었다면 그대로 다시 연다.
    /// (툴바·사이드바·빈 상태 등 문자열이 창 구성 시점에 박히므로 재구성이 가장 확실하다.)
    @objc private func languageChanged() {
        guard let window else { return }
        let wasVisible = window.isVisible
        editorView.flushPendingAnnotationChanges()
        videoEditorView.stop()
        unloadAnimatedImageView()
        window.delegate = nil
        window.close()
        if let boundsObserver {
            NotificationCenter.default.removeObserver(boundsObserver)
            self.boundsObserver = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        NotificationCenter.default.removeObserver(self, name: .libraryDidChange, object: nil)
        NotificationCenter.default.removeObserver(self, name: .hotkeyChanged, object: nil)
        self.window = nil
        previewContainer = nil
        splitViewController = nil
        styleControls = nil
        if wasVisible { showWindow() }
    }

    private func buildSidebar() -> NSView {
        let flow = NSCollectionViewFlowLayout()
        flow.minimumInteritemSpacing = ThumbnailGrid.spacing
        flow.minimumLineSpacing = ThumbnailGrid.spacing
        flow.sectionInset = NSEdgeInsets(top: 4, left: ThumbnailGrid.inset, bottom: 14, right: ThumbnailGrid.inset)
        flow.headerReferenceSize = NSSize(width: 0, height: 28)
        collectionView.collectionViewLayout = flow
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.isSelectable = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.register(ThumbnailItem.self, forItemWithIdentifier: itemIdentifier)
        collectionView.register(ThumbnailSectionHeader.self,
                                forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                                withIdentifier: headerIdentifier)
        // 썸네일을 다른 앱(Finder/메일/슬랙 등)으로 끌어다 놓으면 실제 파일이 첨부되도록
        // 앱 바깥 드래그를 복사 동작으로 허용한다.
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        // 앱 안(편집기)으로 끌어 놓으면 이미지 얹기 — 같은 파일(주석이 있으면 합성본)을 복사로 넘긴다.
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: true)
        // 썸네일 우클릭 → 컨텍스트 메뉴
        collectionView.menuProvider = { [weak self] indexPath in
            guard let self, self.item(at: indexPath) != nil else { return nil }
            self.select(indexPath)     // 우클릭한 항목을 선택 + 미리보기로
            let menu = NSMenu()
            for (title, action) in [(loc("Copy to Clipboard", "클립보드에 복사"), #selector(self.copySelected)),
                                    (loc("Pin to Screen", "화면에 고정"), #selector(self.pinSelected)),
                                    (loc("Reveal in Finder", "Finder에서 보기"), #selector(self.revealSelected)),
                                    (loc("Save As…", "다른 이름으로 저장…"), #selector(self.saveSelected))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let trash = NSMenuItem(title: loc("Move to Trash", "휴지통으로 이동"), action: #selector(self.deleteSelected), keyEquivalent: "")
            trash.target = self
            menu.addItem(trash)
            return menu
        }

        // 폭 0에서 첫 배치가 일어나면 카드가 컨테이너보다 넓다는 경고가 난다 → 사이드바 최소 폭으로 시작한다.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        collectionView.frame = NSRect(x: 0, y: 0, width: 200, height: 400)
        scroll.documentView = collectionView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false          // 사이드바 재질이 비치도록
        scroll.automaticallyAdjustsContentInsets = true
        // 카드가 쓸 수 있는 폭(스크롤바 제외)은 clip view가 정확히 안다.
        scroll.tile()                            // 스크롤바 자리를 뺀 폭으로 첫 배치를 시작한다
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(sidebarFrameChanged),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    private func buildPreview() -> NSView {
        let previewContainer = CanvasView(color: Self.canvasColor)
        self.previewContainer = previewContainer

        editorView.onImageChanged = { [weak self] in
            guard let self else { return }
            self.updateWindowSubtitle()
            DispatchQueue.main.async {
                self.previewScroll.zoomToFit()
                self.window?.makeFirstResponder(self.editorView)
            }
        }
        editorView.onCropProgress = { [weak self] progressed in
            self?.cropDoneButton.isHidden = !progressed
            self?.cropCancelButton.isHidden = !progressed
        }
        editorView.onDidCopy = { [weak self] in
            self?.showToast(loc("Copied to clipboard", "클립보드에 복사됨"))
        }
        // 크롭 적용/되돌리기로 이미지가 바뀌면 라이브러리 파일에 반영하고 썸네일만 갱신.
        // (에디터를 reload하지 않으므로 undo 스택이 보존된다 → 크롭도 ⌘Z로 되돌릴 수 있음)
        editorView.onEditCommitted = { [weak self] in
            self?.persistCurrentEdit()
        }
        editorView.onToolChanged = { [weak self] tool in
            self?.syncToolControl(to: tool)
        }
        // 주석을 선택하면 툴바의 색·굵기가 그 주석을 가리키고, 이후 변경은 그 주석에 적용된다.
        // (툴바 = "현재 스타일": 선택된 것과 앞으로 그릴 것 모두에 해당)
        // 주석은 사이드카 JSON으로 항목별 보관 — 다른 캡처를 보고 돌아와도 편집이 이어진다.
        editorView.onAnnotationsChanged = { [weak self] in
            guard let self, let item = self.selectedItem, item.kind == .image, let image = self.editorView.baseCGImage() else { return }
            CaptureLibrary.shared.saveAnnotations(self.editorView.annotationsData(), assets: self.editorView.annotationAssets(),
                                                  for: item.url, image: image, scale: self.editorView.imageScale)
        }
        editorView.onSelectionChanged = { [weak self] annotation in
            guard let self, let annotation else { return }
            if case .mosaic = annotation.kind { return }
            if annotation.isImage { return }         // 얹은 이미지는 색·굵기가 없다
            self.editorView.strokeColor = annotation.color
            self.editorView.strokeWidth = annotation.width
            self.colorWell.color = annotation.color
            self.widthSlider.doubleValue = Double(annotation.width)
            self.updateWidthLabel()
        }
        videoEditorView.onToast = { [weak self] message in
            self?.showToast(message)
        }
        videoEditorView.onOutputCreated = { [weak self] url in
            guard let self else { return }
            self.selectLatestPending = true
            CaptureLibrary.shared.fileDidChange(url)
        }

        previewScroll.configure()
        previewScroll.documentView = editorView
        previewScroll.backgroundColor = Self.canvasColor
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(previewScroll)

        // 배율 표시: 스크롤뷰 bounds가 바뀔 때(줌·핀치 포함)마다 갱신.
        previewScroll.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                                object: previewScroll.contentView,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateZoomLabel()
                self?.previewScroll.updateDocumentShadow()
            }
        }

        videoEditorView.translatesAutoresizingMaskIntoConstraints = false
        videoEditorView.isHidden = true
        previewContainer.addSubview(videoEditorView)

        buildEmptyState()
        previewContainer.addSubview(emptyState)

        // 크롭 진행 시 떠오르는 [완료]/[취소] 버튼
        cropDoneButton.bezelStyle = .rounded
        cropDoneButton.controlSize = .large
        cropDoneButton.keyEquivalent = "\r"
        cropDoneButton.target = self
        cropDoneButton.action = #selector(commitCrop)
        cropDoneButton.isHidden = true
        if #available(macOS 11.0, *) { cropDoneButton.bezelColor = Brand.red }
        cropCancelButton.bezelStyle = .rounded
        cropCancelButton.controlSize = .large
        cropCancelButton.target = self
        cropCancelButton.action = #selector(cancelCrop)
        cropCancelButton.isHidden = true
        let cropButtons = NSStackView(views: [cropCancelButton, cropDoneButton])
        cropButtons.orientation = .horizontal
        cropButtons.spacing = 8
        cropButtons.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(cropButtons)

        // 배율 알약 — [−] 80% [+], 숫자를 누르면 창에 맞춤.
        zoomButton.bezelStyle = .inline
        zoomButton.isBordered = false
        zoomButton.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        zoomButton.contentTintColor = .labelColor
        zoomButton.toolTip = loc("Fit to window (⌘0) · zoom with ⌘+/⌘- or ⌘+scroll", "창에 맞춤 (⌘0) · ⌘+/⌘- 또는 ⌘+스크롤로 확대/축소")
        zoomButton.target = self
        zoomButton.action = #selector(zoomFit)
        zoomButton.widthAnchor.constraint(equalToConstant: 46).isActive = true
        let zoomRow = NSStackView(views: [zoomStepButton(symbol: "minus", tip: loc("Zoom out (⌘-)", "축소 (⌘-)"), action: #selector(zoomOut)),
                                          zoomButton,
                                          zoomStepButton(symbol: "plus", tip: loc("Zoom in (⌘+)", "확대 (⌘+)"), action: #selector(zoomIn))])
        zoomRow.orientation = .horizontal
        zoomRow.spacing = 0
        zoomRow.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        configureBadge(zoomBadge, content: zoomRow)
        previewContainer.addSubview(zoomBadge)

        infoLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        infoLabel.textColor = .labelColor
        let infoRow = NSStackView(views: [infoLabel])
        infoRow.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        configureBadge(infoBadge, content: infoRow)
        previewContainer.addSubview(infoBadge)

        NSLayoutConstraint.activate([
            previewScroll.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            previewScroll.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            previewScroll.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            previewScroll.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),

            videoEditorView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            videoEditorView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            videoEditorView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            videoEditorView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),

            emptyState.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            emptyState.widthAnchor.constraint(lessThanOrEqualToConstant: 360),

            cropButtons.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            cropButtons.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -18),

            zoomBadge.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor, constant: -14),
            zoomBadge.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -14),
            infoBadge.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 14),
            infoBadge.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: -14)
        ])
        return previewContainer
    }

    /// 캔버스: 캡처의 흰 바탕과 어두운 바탕이 모두 또렷이 떠 보이는 중간 톤.
    private static let canvasColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.115, green: 0.12, blue: 0.13, alpha: 1)
            : NSColor(srgbRed: 0.905, green: 0.91, blue: 0.92, alpha: 1)
    }

    /// 캔버스 위에 떠 있는 정보·배율 알약의 공통 모양.
    private func configureBadge(_ badge: NSGlassEffectView, content: NSStackView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        content.alignment = .centerY
        content.heightAnchor.constraint(equalToConstant: 30).isActive = true
        badge.contentView = content
        badge.cornerRadius = 15
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: badge.trailingAnchor),
            content.topAnchor.constraint(equalTo: badge.topAnchor),
            content.bottomAnchor.constraint(equalTo: badge.bottomAnchor)
        ])
    }

    private func zoomStepButton(symbol: String, tip: String, action: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)) ?? NSImage(),
                              target: self, action: action)
        button.isBordered = false
        button.toolTip = tip
        button.setAccessibilityLabel(tip)
        button.widthAnchor.constraint(equalToConstant: 28).isActive = true
        button.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return button
    }

    private func buildEmptyState() {
        // 언어 변경으로 창을 다시 지을 때 이전 내용이 겹쳐 쌓이지 않게 비운다.
        for view in emptyState.arrangedSubviews {
            emptyState.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 44, weight: .light)
        let icon = NSImageView(image: NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig) ?? NSImage())
        icon.contentTintColor = .tertiaryLabelColor

        let title = NSTextField(labelWithString: loc("No captures yet", "아직 캡처가 없어요"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.alignment = .center

        emptyHintLabel.font = .systemFont(ofSize: 12)
        emptyHintLabel.textColor = .tertiaryLabelColor
        emptyHintLabel.alignment = .center
        refreshEmptyHint()

        let captureButton = NSButton(title: loc("Capture Now", "지금 캡처"), target: self, action: #selector(captureNow))
        AppAppearance.accentButton(captureButton)
        captureButton.controlSize = .large

        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 8
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addArrangedSubview(icon)
        emptyState.addArrangedSubview(title)
        emptyState.addArrangedSubview(emptyHintLabel)
        emptyState.setCustomSpacing(16, after: emptyHintLabel)
        emptyState.addArrangedSubview(captureButton)
        emptyState.isHidden = true
    }

    @objc private func refreshEmptyHint() {
        let shortcut = HotkeyFormatter.displayString(keyCode: Settings.shared.hotKeyCode,
                                                     carbonModifiers: Settings.shared.hotKeyModifiers)
        emptyHintLabel.stringValue = loc("Press \(shortcut) to capture anywhere on screen.\nResults land on the clipboard and collect here.", "\(shortcut) 를 누르면 화면 어디서든 캡처할 수 있고,\n결과는 클립보드와 여기에 함께 담깁니다.")
    }

    /// 주석 스타일(색·굵기)은 툴바의 한 항목(스타일)으로 항상 보인다 — 편집/주석 그룹과 같은 밀도로.
    private func buildStyleControls() -> NSView {
        colorWell.color = Brand.red
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        if #available(macOS 13.0, *) { colorWell.colorWellStyle = .minimal }
        colorWell.widthAnchor.constraint(equalToConstant: 28).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 22).isActive = true
        colorWell.toolTip = loc("Annotation color (numbers · text · callouts · arrows · shapes)", "주석 색상 (번호·텍스트·말풍선·화살표·도형)")

        widthSlider.minValue = 1
        widthSlider.maxValue = 20
        widthSlider.doubleValue = Double(editorView.strokeWidth)
        widthSlider.isContinuous = true
        widthSlider.controlSize = .small
        widthSlider.target = self
        widthSlider.action = #selector(widthChanged(_:))
        widthSlider.widthAnchor.constraint(equalToConstant: 76).isActive = true
        widthSlider.toolTip = loc("Stroke width · text size (1–20px)", "선 굵기 · 텍스트 크기 (1–20px)")

        widthLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        widthLabel.textColor = .secondaryLabelColor
        // 오른쪽 정렬 + 고정폭: 값이 1→20으로 변해도 "px"가 같은 자리에 붙어 캡슐 오른쪽 여백이 일정하다.
        widthLabel.alignment = .right
        widthLabel.widthAnchor.constraint(equalToConstant: 30).isActive = true
        updateWidthLabel()

        let row = NSStackView(views: [colorWell, widthSlider, widthLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setCustomSpacing(6, after: widthSlider)
        // 커스텀 뷰 툴바 항목은 캡슐이 뷰에 딱 붙는다 — 세그먼트 그룹과 같은 밀도로 보이게 안쪽 여백을 직접 준다.
        row.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 7)
        return row
    }

    private func updateWidthLabel() {
        widthLabel.stringValue = "\(Int(editorView.strokeWidth))px"
        menuWidthLabel.stringValue = widthLabel.stringValue
    }

    // MARK: 툴바
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator,
         ToolbarID.editTools, ToolbarID.annotateTools, ToolbarID.style, ToolbarID.undo, ToolbarID.redo,
         .flexibleSpace,
         ToolbarID.copy, ToolbarID.save, ToolbarID.reveal, ToolbarID.delete]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.editTools:
            configure(editToolControl,
                      symbols: ["cursorarrow", "crop", "arrow.down.and.line.horizontal.and.arrow.up", "arrow.right.and.line.vertical.and.arrow.left"],
                      tips: [loc("Select (V) · drag to move, arrow keys 1px, ⇧+arrows 10px, handles to resize. Clicking an annotation moves it in any tool; ⌥-drag draws on top", "선택 (V) · 드래그로 이동, 방향키로 1px, ⇧방향키로 10px, 핸들로 크기 조절. 다른 도구에서도 주석 위 클릭은 이동, ⌥드래그는 겹쳐 그리기"),
                             loc("Crop (C · drag, then ⏎ to apply)", "크롭 (C · 드래그 후 ⏎ 적용)"),
                             loc("Cut horizontal strip — removes the dragged band and reduces height", "가로 띠 잘라내기 — 위아래로 드래그한 구간을 없애고 높이를 줄임"),
                             loc("Cut vertical strip — removes the dragged band and reduces width", "세로 띠 잘라내기 — 좌우로 드래그한 구간을 없애고 너비를 줄임")])
            return viewItem(itemIdentifier, view: editToolControl, label: loc("Edit", "편집"))
        case ToolbarID.annotateTools:
            configure(annotateToolControl,
                      symbols: ["pencil.tip", "1.circle", "textformat", "text.bubble", "arrow.up.right", "rectangle", "circle", "checkerboard.rectangle"],
                      tips: [loc("Freehand Pen (P · drag to draw freely)", "자유 펜 (P · 드래그로 자유롭게 표시)"), loc("Numbers ➊–➒ (N · click)", "번호 ➊–➒ (N · 클릭)"), loc("Text (T · click, then type)", "텍스트 (T · 클릭 후 입력)"), loc("Callout (B · drag from the point of interest)", "말풍선 (B · 가리킬 곳에서 드래그)"), loc("Arrow (A · ⇧ snaps to 45°)", "화살표 (A · ⇧ 45° 스냅)"), loc("Rectangle (R · ⇧ square)", "사각형 (R · ⇧ 정사각형)"), loc("Ellipse (O · ⇧ circle)", "원 (O · ⇧ 정원)"), loc("Mosaic (M · drag)", "모자이크 (M · 드래그)")])
            return viewItem(itemIdentifier, view: annotateToolControl, label: loc("Annotate", "주석"))
        case ToolbarID.style:
            if styleControls == nil { styleControls = buildStyleControls() }
            return viewItem(itemIdentifier, view: styleControls!, label: loc("Style", "스타일"))
        case ToolbarID.undo:
            return actionItem(itemIdentifier, symbol: "arrow.uturn.backward", label: loc("Undo", "되돌리기"), tip: loc("Undo (⌘Z)", "되돌리기 (⌘Z)"), action: #selector(undoEdit), priority: .low)
        case ToolbarID.redo:
            return actionItem(itemIdentifier, symbol: "arrow.uturn.forward", label: loc("Redo", "다시 실행"), tip: loc("Redo (⇧⌘Z)", "다시 실행 (⇧⌘Z)"), action: #selector(redoEdit), priority: .low)
        case ToolbarID.copy:
            return actionItem(itemIdentifier, symbol: "doc.on.clipboard", label: loc("Copy", "복사"), tip: loc("Copy to clipboard (⌘C)", "클립보드에 복사 (⌘C)"), action: #selector(copySelected))
        case ToolbarID.save:
            return actionItem(itemIdentifier, symbol: "square.and.arrow.down", label: loc("Save", "저장"), tip: loc("Save As…", "다른 이름으로 저장…"), action: #selector(saveSelected))
        case ToolbarID.reveal:
            return actionItem(itemIdentifier, symbol: "folder", label: "Finder", tip: loc("Reveal in Finder", "Finder에서 보기"), action: #selector(revealSelected))
        case ToolbarID.delete:
            return actionItem(itemIdentifier, symbol: "trash", label: loc("Delete", "삭제"), tip: loc("Move to Trash (⌫)", "휴지통으로 이동 (⌫)"), action: #selector(deleteSelected))
        default:
            return nil
        }
    }

    private func configure(_ control: NSSegmentedControl, symbols: [String], tips: [String]) {
        // 언어 변경 후 재구성 시 툴팁도 새 언어로 다시 박아야 하므로 매번 전체를 다시 설정한다.
        let alreadySized = control.segmentCount == symbols.count
        control.segmentCount = symbols.count
        control.segmentStyle = .automatic
        for (i, symbol) in symbols.enumerated() {
            let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tips[i])
                ?? NSImage(systemSymbolName: "rectangle.compress.vertical", accessibilityDescription: tips[i])
            control.setImage(image, forSegment: i)
            control.setToolTip(tips[i], forSegment: i)
            control.setWidth(30, forSegment: i)
        }
        if !alreadySized { control.selectedSegment = -1 }   // 재구성 시엔 현재 도구 선택 유지
    }

    private func viewItem(_ id: NSToolbarItem.Identifier, view: NSView, label: String) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = view
        item.label = label
        item.paletteLabel = label
        // 창이 좁아져 »(더보기) 메뉴로 밀려나면 뷰 대신 이 메뉴가 보인다. 없으면 더보기 메뉴가 비어
        // "눌러도 아무것도 안 뜨는" 버튼이 된다.
        item.menuFormRepresentation = overflowMenuItem(for: id, label: label)
        return item
    }

    /// 뷰 기반 툴바 항목(편집·주석·스타일)의 더보기 메뉴 표현.
    private func overflowMenuItem(for id: NSToolbarItem.Identifier, label: String) -> NSMenuItem {
        let root = NSMenuItem(title: label, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: label)
        func toolEntry(_ title: String, _ tool: EditorImageView.Tool) {
            let entry = NSMenuItem(title: title, action: #selector(selectToolFromMenu(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = Self.menuTools.firstIndex(of: tool) ?? -1
            menu.addItem(entry)
        }
        switch id {
        case ToolbarID.editTools:
            toolEntry(loc("Select", "선택") + "  V", .none)
            toolEntry(loc("Crop", "크롭") + "  C", .crop)
            toolEntry(loc("Cut Horizontal Strip", "가로 띠 잘라내기"), .cutHorizontal)
            toolEntry(loc("Cut Vertical Strip", "세로 띠 잘라내기"), .cutVertical)
        case ToolbarID.annotateTools:
            toolEntry(loc("Freehand Pen", "자유 펜") + "  P", .pen)
            toolEntry(loc("Numbers", "번호") + "  N", .number)
            toolEntry(loc("Text", "텍스트") + "  T", .text)
            toolEntry(loc("Callout", "말풍선") + "  B", .callout)
            toolEntry(loc("Arrow", "화살표") + "  A", .arrow)
            toolEntry(loc("Rectangle", "사각형") + "  R", .rectangle)
            toolEntry(loc("Ellipse", "원") + "  O", .ellipse)
            toolEntry(loc("Mosaic", "모자이크") + "  M", .mosaic)
        case ToolbarID.style:
            // 스타일은 메뉴 항목 목록이 아니라 툴바에 있던 색상 웰 + 굵기 슬라이더를 그대로 보여 준다.
            let entry = NSMenuItem(title: label, action: nil, keyEquivalent: "")
            if menuStyleView == nil { menuStyleView = buildMenuStyleControls() }
            entry.view = menuStyleView
            menu.addItem(entry)
            menu.delegate = self          // 열릴 때 현재 색·굵기로 동기화
        default:
            break
        }
        root.submenu = menu
        return root
    }

    /// 더보기 메뉴의 tag ↔ 도구 매핑 (편집 도구 + 주석 도구 순서).
    private static let menuTools: [EditorImageView.Tool] = [.none, .crop, .cutHorizontal, .cutVertical,
                                                            .pen, .number, .text, .callout, .arrow, .rectangle, .ellipse, .mosaic]

    @objc private func selectToolFromMenu(_ sender: NSMenuItem) {
        guard Self.menuTools.indices.contains(sender.tag) else { return }
        editorView.tool = Self.menuTools[sender.tag]
        window?.makeFirstResponder(editorView)
    }

    /// 더보기 메뉴용 스타일 컨트롤: 툴바와 같은 구성(색상 웰 · 굵기 슬라이더 · px 표시), 메뉴 폭에 맞춘 여백.
    private func buildMenuStyleControls() -> NSView {
        menuColorWell.color = colorWell.color
        menuColorWell.target = self
        menuColorWell.action = #selector(colorChanged(_:))
        if #available(macOS 13.0, *) { menuColorWell.colorWellStyle = .minimal }
        menuColorWell.widthAnchor.constraint(equalToConstant: 28).isActive = true
        menuColorWell.heightAnchor.constraint(equalToConstant: 22).isActive = true

        menuWidthSlider.minValue = 1
        menuWidthSlider.maxValue = 20
        menuWidthSlider.doubleValue = Double(editorView.strokeWidth)
        menuWidthSlider.isContinuous = true
        menuWidthSlider.controlSize = .small
        menuWidthSlider.target = self
        menuWidthSlider.action = #selector(widthChanged(_:))
        menuWidthSlider.widthAnchor.constraint(equalToConstant: 140).isActive = true

        menuWidthLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        menuWidthLabel.textColor = .secondaryLabelColor
        menuWidthLabel.alignment = .right
        menuWidthLabel.widthAnchor.constraint(equalToConstant: 34).isActive = true
        updateWidthLabel()

        let row = NSStackView(views: [menuColorWell, menuWidthSlider, menuWidthLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = true
        row.frame = NSRect(x: 0, y: 0, width: 28 + 8 + 140 + 8 + 34 + 28, height: 30)
        return row
    }

    func menuWillOpen(_ menu: NSMenu) {
        // 더보기 메뉴의 스타일 컨트롤을 현재 값으로 맞춘다.
        menuColorWell.color = colorWell.color
        menuWidthSlider.doubleValue = Double(editorView.strokeWidth)
        updateWidthLabel()
    }

    /// 더보기 메뉴 항목의 활성/체크 상태. 툴바 항목 검증과 같은 기준을 쓴다.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let hasImage = selectedItem?.kind == .image
        switch menuItem.action {
        case #selector(selectToolFromMenu(_:)):
            let isCurrent = Self.menuTools.indices.contains(menuItem.tag) && Self.menuTools[menuItem.tag] == editorView.tool
            menuItem.state = isCurrent ? .on : .off
            return hasImage
        case #selector(undoEdit):
            return hasImage && editorView.canUndo
        case #selector(redoEdit):
            return hasImage && editorView.canRedo
        case #selector(copySelected), #selector(pinSelected):
            return hasImage
        case #selector(saveSelected), #selector(revealSelected), #selector(deleteSelected):
            return selectedItem != nil
        case #selector(insertImageFromMenu(_:)):
            return canInsertImage
        default:
            return true
        }
    }

    /// 창이 좁을 때는 키보드로 대신하기 쉬운 되돌리기부터 »로 밀리고, 파일 동작(복사·저장·Finder·삭제)은 끝까지 남는다.
    private func actionItem(_ id: NSToolbarItem.Identifier, symbol: String, label: String, tip: String, action: Selector,
                            priority: NSToolbarItem.VisibilityPriority = .high) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.visibilityPriority = priority
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tip
        item.isBordered = true
        item.target = self
        item.action = action
        let menuForm = NSMenuItem(title: label, action: action, keyEquivalent: "")
        menuForm.target = self
        menuForm.image = item.image
        item.menuFormRepresentation = menuForm
        return item
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case ToolbarID.undo:
            return selectedItem?.kind == .image && editorView.canUndo
        case ToolbarID.redo:
            return selectedItem?.kind == .image && editorView.canRedo
        case ToolbarID.copy:
            return selectedItem?.kind == .image
        case ToolbarID.save, ToolbarID.reveal, ToolbarID.delete:
            return selectedItem != nil
        default:
            return true
        }
    }

    // MARK: 데이터
    @objc private func reload() {
        // 바탕화면 목록 읽기는 백그라운드에서 (TCC 동의창이 메인을 막지 않도록).
        CaptureLibrary.shared.loadItems { [weak self] result in
            switch result {
            case .success(let items): self?.applyItems(items)
            case .failure(let error):
                OperationErrorPresenter.show(error, action: loc("Could not load the library", "라이브러리를 불러오지 못했습니다"))
            }
        }
    }

    private func applyItems(_ items: [LibraryItem]) {
        totalItemCount = items.count
        sections = Self.groupByDate(items)
        collectionView.reloadData()
        updateWindowSubtitle()

        if let url = requestedSelection, let indexPath = indexPath(for: url) {
            requestedSelection = nil
            select(indexPath)
            return
        }
        // 캡처 직후: 이전 선택을 무시하고 방금 저장된 최신(첫) 항목을 선택.
        if selectLatestPending, let first = firstIndexPath {
            selectLatestPending = false
            select(first)
            return
        }

        // 선택 유지(창 닫기 전 보던 항목 복원 포함) 또는 첫 항목 선택
        if let selected = selectedItem, let indexPath = indexPath(for: selected.url) {
            select(indexPath)
        } else if let lastURL = lastSelectedURL, let indexPath = indexPath(for: lastURL) {
            select(indexPath)
        } else if let first = firstIndexPath {
            select(first)
        } else {
            selectedItem = nil
            lastSelectedURL = nil
            editorView.image = nil
            videoEditorView.stop()
            videoEditorView.isHidden = true
            unloadAnimatedImageView()
            previewScroll.isHidden = true
            setBadgesHidden(true)
            emptyState.isHidden = false
            updateWindowSubtitle()
            window?.toolbar?.validateVisibleItems()
        }
    }

    /// 캔버스 왼쪽 아래 정보: 현재 이미지의 픽셀 크기와 전체 항목 수.
    private func updateWindowSubtitle() {
        let countText = loc(totalItemCount == 1 ? "1 item" : "\(totalItemCount) items", "\(totalItemCount)개 항목")
        if selectedItem?.kind == .image, let size = editorView.image?.size, size.width > 0, size.height > 0 {
            infoLabel.stringValue = "\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px  ·  \(countText)"
        } else {
            infoLabel.stringValue = countText
        }
    }

    private func setBadgesHidden(_ hidden: Bool) {
        zoomBadge.isHidden = hidden
        infoBadge.isHidden = hidden
    }

    /// 목록(최신순)을 오늘 / 어제 / 최근 7일 / 이전 섹션으로 나눈다.
    private static func groupByDate(_ items: [LibraryItem]) -> [Section] {
        let calendar = Calendar.current
        let now = Date()
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: today) ?? today

        var buckets: [(String, [LibraryItem])] = [(loc("Today", "오늘"), []), (loc("Yesterday", "어제"), []), (loc("Last 7 Days", "최근 7일"), []), (loc("Earlier", "이전"), [])]
        for item in items {
            if item.date >= today { buckets[0].1.append(item) }
            else if item.date >= yesterday { buckets[1].1.append(item) }
            else if item.date >= weekAgo { buckets[2].1.append(item) }
            else { buckets[3].1.append(item) }
        }
        return buckets.filter { !$0.1.isEmpty }.map { Section(title: $0.0, items: $0.1) }
    }

    private func item(at indexPath: IndexPath) -> LibraryItem? {
        guard sections.indices.contains(indexPath.section),
              sections[indexPath.section].items.indices.contains(indexPath.item) else { return nil }
        return sections[indexPath.section].items[indexPath.item]
    }

    private func indexPath(for url: URL) -> IndexPath? {
        for (s, section) in sections.enumerated() {
            if let i = section.items.firstIndex(where: { $0.url == url }) {
                return IndexPath(item: i, section: s)
            }
        }
        return nil
    }

    private var firstIndexPath: IndexPath? {
        sections.isEmpty ? nil : IndexPath(item: 0, section: 0)
    }

    private func select(_ indexPath: IndexPath) {
        guard let item = item(at: indexPath) else { return }
        collectionView.selectionIndexPaths = [indexPath]
        collectionView.scrollToItems(at: [indexPath], scrollPosition: .nearestHorizontalEdge)
        showPreview(item)
    }

    private func showPreview(_ item: LibraryItem) {
        // 목록 알림만으로 같은 이미지의 편집/되돌리기 상태를 초기화하지 않는다.
        if selectedItem?.url == item.url, item.kind == .image, editorView.image != nil { return }
        previewGeneration += 1
        editorView.flushPendingAnnotationChanges()     // 이전 항목의 마지막 편집을 먼저 저장
        selectedItem = item
        lastSelectedURL = item.url
        emptyState.isHidden = true
        cropDoneButton.isHidden = true
        cropCancelButton.isHidden = true
        switch item.kind {
        case .video:
            editorView.image = nil
            unloadAnimatedImageView()
            previewScroll.isHidden = true
            setBadgesHidden(true)
            videoEditorView.isHidden = false
            videoEditorView.load(url: item.url)
        case .animatedImage:
            editorView.image = nil
            videoEditorView.stop()
            videoEditorView.isHidden = true
            previewScroll.isHidden = true
            setBadgesHidden(true)
            showAnimatedImagePreview(item)
        case .image:
            videoEditorView.stop()
            videoEditorView.isHidden = true
            unloadAnimatedImageView()
            previewScroll.isHidden = false
            setBadgesHidden(false)
            showImagePreview(item)
        }
        updateWindowSubtitle()
        window?.toolbar?.validateVisibleItems()
    }

    private func showAnimatedImagePreview(_ item: LibraryItem) {
        let webView: WKWebView
        if let existing = animatedImageView {
            webView = existing
        } else if let container = previewContainer {
            let created = WKWebView()
            created.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(created, positioned: .below, relativeTo: emptyState)
            NSLayoutConstraint.activate([
                created.topAnchor.constraint(equalTo: container.topAnchor, constant: 18),
                created.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
                created.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
                created.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -18)
            ])
            animatedImageView = created
            webView = created
        } else {
            return
        }
        webView.isHidden = false
        webView.loadFileURL(item.url, allowingReadAccessTo: item.url.deletingLastPathComponent())
    }

    private func unloadAnimatedImageView() {
        guard let webView = animatedImageView else { return }
        webView.stopLoading()
        webView.removeFromSuperview()
        animatedImageView = nil
    }

    private func showImagePreview(_ item: LibraryItem) {
        let generation = previewGeneration
        editorView.image = nil
        CaptureLibrary.shared.loadDocument(at: item.url) { [weak self] result in
            guard let self, self.previewGeneration == generation, self.selectedItem?.url == item.url else { return }
            switch result {
            case .success(let (image, annotations, assets)):
                self.fadeInPreview()
                self.editorView.image = image
                if let annotations { self.editorView.restoreAnnotations(from: annotations, assets: assets) }
            case .failure(let error):
                OperationErrorPresenter.show(error, action: loc("Could not open the image", "이미지를 열지 못했습니다"))
            }
        }
    }

    /// 항목을 넘길 때 새 그림이 툭 끊기지 않고 스며들게 한다.
    private func fadeInPreview() {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.16
        previewScroll.wantsLayer = true
        previewScroll.layer?.add(fade, forKey: "preview")
    }

    private func updateZoomLabel() {
        let scale = window?.backingScaleFactor ?? 2
        // 에디터 문서는 픽셀 크기라, 화면 픽셀 1:1이 100%가 되도록 백킹 배율을 곱한다.
        let percent = Int((previewScroll.magnification * scale * 100).rounded())
        zoomButton.title = "\(percent)%"
    }

    // MARK: NSCollectionView
    func numberOfSections(in collectionView: NSCollectionView) -> Int {
        sections.count
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        sections[section].items.count
    }

    func collectionView(_ collectionView: NSCollectionView,
                        viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        let header = collectionView.makeSupplementaryView(ofKind: kind, withIdentifier: headerIdentifier, for: indexPath)
        (header as? ThumbnailSectionHeader)?.configure(title: sections[indexPath.section].title,
                                                       count: sections[indexPath.section].items.count)
        return header
    }

    func collectionView(_ collectionView: NSCollectionView, layout collectionViewLayout: NSCollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> NSSize {
        ThumbnailGrid.itemSize(forWidth: sidebarContentWidth)
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: itemIdentifier, for: indexPath) as! ThumbnailItem
        guard let libraryItem = item(at: indexPath) else { return cell }
        // 셀 재사용 대비: 비동기 로드 후 셀이 가리키는 URL이 그대로일 때만 적용.
        cell.configure(with: libraryItem)
        cell.onCopy = { [weak self, weak cell] in
            if self?.copyImageFile(at: libraryItem.url) == true { cell?.confirmCopied() }
        }
        cell.onPin = { [weak self] in self?.pinImageFile(at: libraryItem.url) }
        cell.onTrash = { [weak self] in self?.moveToTrash(libraryItem.url) }
        cell.thumbnail = nil
        CaptureLibrary.shared.thumbnail(for: libraryItem.url) { image in
            if cell.representedURL == libraryItem.url { cell.thumbnail = image }
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        if let indexPath = indexPaths.first, let item = item(at: indexPath) {
            showPreview(item)
        }
    }

    // MARK: 드래그앤드롭 (썸네일 → 외부 앱 파일 첨부)
    func collectionView(_ collectionView: NSCollectionView,
                        canDragItemsAt indexPaths: Set<IndexPath>,
                        with event: NSEvent) -> Bool {
        true
    }

    /// 항목의 파일 URL을 pasteboard에 실어, 드롭한 곳에 파일 자체가 전달되게 한다.
    /// 주석(모자이크 가림 포함)은 사이드카에만 있으므로, 주석이 있으면 합성본을 같은 이름의 임시 파일로 넘긴다.
    /// 합성에 실패하면 가리기 전 원본이 나가지 않도록 드래그하지 않는다.
    func collectionView(_ collectionView: NSCollectionView,
                        pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard let item = item(at: indexPath) else { return nil }
        guard item.kind == .image else { return item.url as NSURL }
        return dragFileURL(for: item) as NSURL?
    }

    private func dragFileURL(for item: LibraryItem) -> URL? {
        let png: Data?
        if selectedItem?.url == item.url, editorView.image != nil {
            // 보고 있는 항목은 편집기 상태가 가장 최신이다(저장 예약 중인 주석 포함).
            editorView.flushPendingAnnotationChanges()
            guard editorView.annotationsData() != nil else { return item.url }
            png = editorView.renderedPNGData()
        } else {
            switch CaptureLibrary.shared.loadDocumentData(at: item.url) {
            case .success(let document):
                guard let annotations = document.annotations else { return item.url }
                png = EditorImageView.flattenedPNG(imageData: document.image, annotations: annotations,
                                                   assets: document.assets)
            case .failure(let error):
                NSLog("Drag export failed for %@: %@", item.url.lastPathComponent, error.localizedDescription)
                return nil
            }
        }
        guard let png else { return nil }
        return CaptureLibrary.writeDragCopy(png, named: item.url.lastPathComponent)
    }

    // MARK: 파일 단위 동작 (썸네일 HUD · 사이드바 카드 공용)

    /// 공유해도 되는 파일: 주석(모자이크 가림 포함)이 있으면 합성본, 없으면 원본. 합성에 실패하면 nil.
    func shareableFileURL(for url: URL) -> URL? {
        let item = LibraryItem(url: url, date: Date())
        return item.kind == .image ? dragFileURL(for: item) : url
    }

    @discardableResult
    func copyImageFile(at url: URL) -> Bool {
        guard LibraryItem(url: url, date: Date()).kind == .image,
              let source = shareableFileURL(for: url), let data = try? Data(contentsOf: source) else {
            showToast(loc("Could not copy the image", "이미지를 복사하지 못했습니다"), symbol: "exclamationmark.triangle.fill")
            return false
        }
        CaptureOutput.copyToClipboard(pngData: data)
        return true
    }

    func pinImageFile(at url: URL, near point: CGPoint? = nil) {
        guard let source = shareableFileURL(for: url), let data = try? Data(contentsOf: source),
              let rep = NSBitmapImageRep(data: data), let image = rep.cgImage else {
            showToast(loc("Could not pin the image", "이미지를 고정하지 못했습니다"), symbol: "exclamationmark.triangle.fill")
            return
        }
        // PNG에 기록된 DPI로 원래 화면에서 보던 배율을 되찾는다.
        let scale = rep.size.width > 0 ? CGFloat(rep.pixelsWide) / rep.size.width : 1
        PinnedImage.pin(image, scale: scale, near: point ?? window.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) })
    }

    @objc private func pinSelected() {
        guard let item = selectedItem, item.kind == .image else { return }
        pinImageFile(at: item.url)
    }

    func moveToTrash(_ url: URL) {
        editorView.flushPendingAnnotationChanges()
        // 보고 있던 항목을 지우면 목록 맨 위로 튀지 않고 바로 옆 항목으로 넘어간다.
        let neighbor = selectedItem?.url == url ? neighborURL(of: url) : nil
        CaptureLibrary.shared.delete(LibraryItem(url: url, date: Date())) { [weak self] result in
            switch result {
            case .success:
                if self?.selectedItem?.url == url {
                    self?.selectedItem = nil
                    self?.requestedSelection = neighbor
                }
                self?.showToast(loc("Moved to Trash", "휴지통으로 이동함"), symbol: "trash.fill")
            case .failure(let error):
                OperationErrorPresenter.show(error, action: loc("Could not move to Trash", "휴지통으로 이동하지 못했습니다"))
            }
        }
    }

    private func neighborURL(of url: URL) -> URL? {
        let all = sections.flatMap(\.items)
        guard let index = all.firstIndex(where: { $0.url == url }) else { return nil }
        if all.indices.contains(index + 1) { return all[index + 1].url }
        return index > 0 ? all[index - 1].url : nil
    }

    // MARK: 편집 도구 액션
    @objc private func editToolChanged(_ sender: NSSegmentedControl) {
        guard editTools.indices.contains(sender.selectedSegment) else { return }
        editorView.tool = editTools[sender.selectedSegment]
        window?.makeFirstResponder(editorView)
    }

    @objc private func annotateToolChanged(_ sender: NSSegmentedControl) {
        guard annotateTools.indices.contains(sender.selectedSegment) else { return }
        editorView.tool = annotateTools[sender.selectedSegment]
        window?.makeFirstResponder(editorView)
    }

    /// 에디터의 현재 도구를 두 세그먼트 그룹에 반영한다.
    private func syncToolControl(to tool: EditorImageView.Tool) {
        editToolControl.selectedSegment = editTools.firstIndex(of: tool) ?? -1
        annotateToolControl.selectedSegment = annotateTools.firstIndex(of: tool) ?? -1
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        editorView.strokeColor = sender.color
        editorView.applyStyleToSelection(color: sender.color, undoKey: "color")
        // 툴바 웰과 더보기 메뉴 웰을 서로 맞춘다.
        if sender !== colorWell { colorWell.color = sender.color }
        if sender !== menuColorWell { menuColorWell.color = sender.color }
    }

    @objc private func widthChanged(_ sender: NSSlider) {
        let width = CGFloat(sender.doubleValue.rounded())
        editorView.strokeWidth = width
        editorView.applyStyleToSelection(width: width, undoKey: "width")
        if sender !== widthSlider { widthSlider.doubleValue = Double(width) }
        if sender !== menuWidthSlider { menuWidthSlider.doubleValue = Double(width) }
        updateWidthLabel()
    }

    @objc private func undoEdit() {
        editorView.undo()
    }

    @objc private func redoEdit() {
        editorView.redo()
    }

    @objc private func copySelected() {
        editorView.copyToClipboard()
    }

    @objc private func captureNow() {
        CaptureCoordinator.shared.startAreaCapture()
    }

    /// 편집 ▸ 이미지 넣기…(⇧⌘I): 이미지 파일을 골라 보이는 영역 가운데에 오브제로 얹는다.
    @objc func insertImageFromMenu(_ sender: Any?) {
        guard canInsertImage, let window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = InsertableImage.acceptedTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = loc("Insert", "넣기")
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            let source = (try? Data(contentsOf: url)).flatMap { InsertableImage.decode(data: $0) }
            guard self.hasOpenImage, let source, self.editorView.insertImage(source) else {
                self.showToast(loc("Could not insert the image", "이미지를 넣지 못했습니다"))
                return
            }
        }
    }

    /// 라이브러리 창이 앞에 있고 이미지 항목이 열려 있을 때만.
    private var canInsertImage: Bool { window?.isKeyWindow == true && hasOpenImage }
    private var hasOpenImage: Bool { selectedItem?.kind == .image && editorView.image != nil }

    private func showToast(_ message: String, symbol: String = "checkmark.circle.fill") {
        guard let content = window?.contentView, window?.isVisible == true else { return }
        toast?.removeFromSuperview()          // 연달아 누르면 겹쳐 쌓이지 않고 새 알림으로 바뀐다
        let pill = HUDSurfaceView(frame: .zero)
        pill.translatesAutoresizingMaskIntoConstraints = false
        toast = pill

        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)) ?? NSImage())
        icon.contentTintColor = symbol == "checkmark.circle.fill" ? .systemGreen : .white
        let label = NSTextField(labelWithString: message)
        label.textColor = .white
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        let row = NSStackView(views: [icon, label])
        row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)
        content.addSubview(pill)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: pill.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -10),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -16),
            pill.centerXAnchor.constraint(equalTo: (previewContainer ?? content).centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -58)
        ])
        content.layoutSubtreeIfNeeded()
        Motion.popIn(pill, scale: 0.86, dy: -12)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                pill.animator().alphaValue = 0
            }, completionHandler: { pill.removeFromSuperview() })
        }
    }

    /// 크롭 적용. 실제 디스크 반영은 editorView.onEditCommitted → persistCurrentEdit()가 맡는다.
    /// (에디터를 reload하지 않아 undo 스택이 살아 있으므로 크롭도 ⌘Z로 되돌릴 수 있다.)
    @objc private func commitCrop() {
        editorView.commitCrop()
        cropDoneButton.isHidden = true
        cropCancelButton.isHidden = true
    }

    @objc private func cancelCrop() {
        editorView.tool = .none
        cropDoneButton.isHidden = true
        cropCancelButton.isHidden = true
    }

    /// 현재 편집 결과(크롭 등)를 선택된 라이브러리 파일에 덮어쓰고, 해당 썸네일만 갱신한다.
    /// 전체 reload를 하지 않으므로 편집 중인 에디터 상태(undo 스택 포함)는 유지된다.
    private func persistCurrentEdit() {
        guard let item = selectedItem,
              item.url.pathExtension.lowercased() == "png",
              let cg = editorView.baseCGImage() else { return }
        CaptureLibrary.shared.saveEdit(image: cg, scale: editorView.imageScale,
                                       annotations: editorView.annotationsData(), assets: editorView.annotationAssets(),
                                       at: item.url) { [weak self] result in
            switch result {
            case .success: self?.refreshThumbnail(for: item.url)
            case .failure(let error):
                SaveRecoveryController.shared.show(error)
            }
        }
    }

    /// 그리드에서 해당 URL 셀의 썸네일만 다시 그린다(선택/스크롤 위치 보존).
    private func refreshThumbnail(for url: URL) {
        CaptureLibrary.shared.invalidateThumbnail(for: url)
        guard let indexPath = indexPath(for: url) else { return }
        CaptureLibrary.shared.thumbnail(for: url) { [weak self] image in
            guard let self,
                  let cell = self.collectionView.item(at: indexPath) as? ThumbnailItem,
                  cell.representedURL == url else { return }
            cell.thumbnail = image
        }
    }

    // MARK: 파일 액션
    @objc private func saveSelected() {
        guard let item = selectedItem else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.url.lastPathComponent
        panel.allowedContentTypes = allowedContentTypes(for: item)
        if panel.runModal() == .OK, let dest = panel.url {
            let completion: (Result<Void, Error>) -> Void = { [weak self] result in
                switch result {
                case .success: self?.showToast(loc("Saved", "저장됨"))
                case .failure(let error):
                    OperationErrorPresenter.show(error, action: loc("Could not export the file", "파일을 내보내지 못했습니다"))
                }
            }
            switch item.kind {
            case .video, .animatedImage:
                CaptureLibrary.shared.exportFile(from: item.url, to: dest, completion: completion)
            case .image:
                editorView.flushPendingAnnotationChanges()
                if dest.resolvingSymlinksInPath().standardizedFileURL == item.url.resolvingSymlinksInPath().standardizedFileURL {
                    editorView.commitFlattenedImage()
                    return
                }
                guard let png = editorView.renderedPNGData() else {
                    completion(.failure(CocoaError(.fileWriteUnknown)))
                    return
                }
                CaptureLibrary.shared.export(data: png, to: dest, completion: completion)
            }
        }
    }

    private func allowedContentTypes(for item: LibraryItem) -> [UTType] {
        switch item.url.pathExtension.lowercased() {
        case "mp4": return [.mpeg4Movie]
        case "gif": return [.gif]
        default: return [.png]
        }
    }

    @objc private func revealSelected() {
        guard let item = selectedItem else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    @objc private func zoomIn() { previewScroll.zoomBy(1.25) }
    @objc private func zoomOut() { previewScroll.zoomBy(0.8) }
    @objc private func zoomFit() { previewScroll.zoomToFit() }

    @objc private func deleteSelected() {
        guard let item = selectedItem else { return }
        moveToTrash(item.url)
    }

    #if DEBUG
    /// 개발용: 창 전체(툴바 포함)를 비트맵으로 그려 저장.
    func debugSnapshot(to path: String, completion: @escaping () -> Void) {
        guard let window else { completion(); return }
        let windowID = CGWindowID(window.windowNumber)
        let defaults = UserDefaults.standard
        if defaults.double(forKey: "SnapshotWidth") > 0 {
            window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY, width: defaults.double(forKey: "SnapshotWidth"),
                                   height: max(460, defaults.double(forKey: "SnapshotHeight"))), display: true)
        }
        if defaults.double(forKey: "SnapshotSidebar") > 0 {
            splitViewController?.splitView.setPosition(defaults.double(forKey: "SnapshotSidebar"), ofDividerAt: 0)
        }
        if defaults.bool(forKey: "SnapshotToast") { showToast(loc("Copied to clipboard", "클립보드에 복사됨")) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if let second = sections.first?.items.indices.dropFirst().first {
                (collectionView.item(at: IndexPath(item: second, section: 0)) as? ThumbnailItem)?.debugSetHovering(true)
            }
            try? await Task.sleep(for: .milliseconds(400))
            // 1순위: 윈도우 서버 합성 결과(재질·툴바 포함). 권한이 없으면 뷰 계층 렌더로 대체.
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
               let scWindow = content.windows.first(where: { $0.windowID == windowID }),
               let result = try? await StillImageCapturer.captureWindow(scWindow) {
                let rep = NSBitmapImageRep(cgImage: result.image)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            } else if let image = DebugStage.ownWindowImage(window) {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            } else if let frameView = window.contentView?.superview,
                      let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) {
                frameView.cacheDisplay(in: frameView.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
            completion()
        }
    }
    #endif

    func windowDidResize(_ notification: Notification) {
        previewScroll.refitIfNeeded()
    }

    private var sidebarContentWidth: CGFloat {
        collectionView.enclosingScrollView?.contentView.frame.width ?? collectionView.bounds.width
    }

    /// 사이드바 폭이 바뀌면 카드 크기와 열 수를 다시 계산한다.
    @objc private func sidebarFrameChanged() {
        let width = sidebarContentWidth
        guard abs(width - lastSidebarWidth) > 0.5 else { return }
        lastSidebarWidth = width
        let context = NSCollectionViewFlowLayoutInvalidationContext()
        context.invalidateFlowLayoutDelegateMetrics = true
        collectionView.collectionViewLayout?.invalidateLayout(with: context)
        previewScroll.refitIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        previewGeneration += 1
        lastSelectedURL = selectedItem?.url ?? lastSelectedURL
        editorView.flushPendingAnnotationChanges()
        videoEditorView.stop()
        unloadAnimatedImageView()
        editorView.image = nil
        selectedItem = nil
        sections.removeAll()
        collectionView.reloadData()
        CaptureLibrary.shared.clearThumbnailCache()
        NotificationCenter.default.removeObserver(self, name: .libraryDidChange, object: nil)
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

/// 미리보기 캔버스 바탕. 라이트/다크가 바뀌면 스스로 다시 칠한다.
private final class CanvasView: NSView {
    private let color: NSColor

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
}

/// 미리 만든 뷰를 그대로 감싸는 얇은 뷰 컨트롤러 (NSSplitViewController 항목용).
private final class ContainerViewController: NSViewController {
    private let contentView: NSView

    init(view: NSView) {
        self.contentView = view
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = contentView
    }
}

/// 썸네일 그리드. 우클릭한 셀 위치를 indexPath로 넘겨 컨텍스트 메뉴를 구성하게 한다.
final class ThumbnailCollectionView: NSCollectionView {
    /// 우클릭한 항목의 indexPath로 표시할 메뉴를 만들어 반환. nil이면 메뉴 없음.
    var menuProvider: ((IndexPath) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let indexPath = indexPathForItem(at: point) else { return nil }
        return menuProvider?(indexPath)
    }
}

/// 사이드바 카드 크기. 폭을 남기지 않고 채우되, 넓히면 열이 늘어난다.
enum ThumbnailGrid {
    static let inset: CGFloat = 12
    static let spacing: CGFloat = 10
    private static let minimumItemWidth: CGFloat = 136

    static func itemSize(forWidth width: CGFloat) -> NSSize {
        // 창을 처음 만들거나 사이드바를 접는 동안에는 폭이 0에 가깝다. 항목이 컨테이너보다 넓으면 레이아웃 경고가 난다.
        let available = max(1, width - inset * 2)
        let columns = max(1, floor((available + spacing) / (minimumItemWidth + spacing)))
        let itemWidth = floor((available - spacing * (columns - 1)) / columns)
        return NSSize(width: itemWidth, height: floor(itemWidth * 0.625) + 28)
    }
}

/// 날짜 섹션 머리글: 이름 + 개수.
final class ThumbnailSectionHeader: NSView, NSCollectionViewElement {
    private let label = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    func configure(title: String, count: Int) {
        label.stringValue = title
        countLabel.stringValue = "\(count)"
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = .systemFont(ofSize: 12, weight: .bold)
        label.textColor = .labelColor
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        countLabel.textColor = .tertiaryLabelColor
        for view in [label, countLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: ThumbnailGrid.inset + 2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            countLabel.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 6),
            countLabel.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 카드 배경. 라이트/다크 전환과 호버·선택 상태를 스스로 다시 칠한다.
private final class ThumbnailCardView: NSView {
    var isSelected = false { didSet { if isSelected != oldValue { refresh(animated: true) } } }
    private(set) var hovering = false
    var onHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh(animated: false)
    }

    /// 스크롤로 카드가 커서 밑을 지나가면 enter/exit가 오지 않는다 → 추적 영역이 갱신될 때 실제 위치로 다시 맞춘다.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeInActiveApp, .mouseEnteredAndExited, .inVisibleRect], owner: self))
        if let window, hovering { setHovering(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))) }
    }

    override func mouseEntered(with event: NSEvent) { setHovering(true) }
    override func mouseExited(with event: NSEvent) { setHovering(false) }

    func setHovering(_ value: Bool) {
        guard value != hovering else { return }
        hovering = value
        refresh(animated: true)
        onHoverChanged?(value)
    }

    func refresh(animated: Bool) {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = isSelected ? Brand.red.withAlphaComponent(0.13)
                : NSColor.labelColor.withAlphaComponent(hovering ? 0.10 : 0.05)
            let border = isSelected ? Brand.red : NSColor.labelColor.withAlphaComponent(0.06)
            layer.borderWidth = isSelected ? 2 : 1
            if animated {
                Motion.animate(layer, "backgroundColor", to: fill.cgColor)
                Motion.animate(layer, "borderColor", to: border.cgColor)
            } else {
                layer.backgroundColor = fill.cgColor
                layer.borderColor = border.cgColor
            }
        }
    }
}

/// 그리드 셀: 썸네일 + 상대 시간 + 종류 배지(GIF/MP4). 커서를 올리면 복사·고정·삭제가 바로 나온다.
final class ThumbnailItem: NSCollectionViewItem {
    private let card = ThumbnailCardView()
    private let thumbView = NSImageView()
    private let timeLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")
    private let actions = NSStackView()
    private var copyButton: HUDIconButton?
    private var pinButton: HUDIconButton?

    var onCopy: (() -> Void)?
    var onPin: (() -> Void)?
    var onTrash: (() -> Void)?

    /// 비동기 썸네일 로드 시 셀 재사용을 구분하기 위한 현재 표시 대상.
    private(set) var representedURL: URL?

    var thumbnail: NSImage? {
        didSet { thumbView.image = thumbnail }
    }

    func confirmCopied() { copyButton?.confirm() }

    func configure(with item: LibraryItem) {
        representedURL = item.url
        timeLabel.stringValue = Self.relativeTime(item.date)
        view.toolTip = item.url.lastPathComponent
        copyButton?.isHidden = item.kind != .image
        pinButton?.isHidden = item.kind != .image
        switch item.kind {
        case .image:
            badgeLabel.isHidden = true
        case .animatedImage:
            badgeLabel.isHidden = false
            badgeLabel.stringValue = "GIF"
        case .video:
            badgeLabel.isHidden = false
            badgeLabel.stringValue = item.url.pathExtension.uppercased()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        card.setHovering(false)
        onCopy = nil
        onPin = nil
        onTrash = nil
    }

    override func loadView() {
        view = card
        card.refresh(animated: false)
        card.onHoverChanged = { [weak self] in self?.showActions($0) }

        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        thumbView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        thumbView.unregisterDraggedTypes()
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(thumbView)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.lineBreakMode = .byTruncatingTail
        timeLabel.maximumNumberOfLines = 1
        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(timeLabel)

        badgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        badgeLabel.textColor = .white
        badgeLabel.alignment = .center
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.backgroundColor = NSColor(white: 0, alpha: 0.6).cgColor
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.isHidden = true
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(badgeLabel)

        let copy = HUDIconButton(symbol: "doc.on.doc", tip: loc("Copy to clipboard", "클립보드에 복사"), side: 24, pointSize: 11) { [weak self] in self?.onCopy?() }
        let pin = HUDIconButton(symbol: "pin", tip: loc("Pin to screen", "화면에 고정"), side: 24, pointSize: 11) { [weak self] in self?.onPin?() }
        let trash = HUDIconButton(symbol: "trash", tip: loc("Move to Trash", "휴지통으로 이동"), side: 24, pointSize: 11, destructive: true) { [weak self] in self?.onTrash?() }
        copyButton = copy
        pinButton = pin
        [copy, pin, trash].forEach(actions.addArrangedSubview)
        actions.spacing = 1
        actions.edgeInsets = NSEdgeInsets(top: 3, left: 3, bottom: 3, right: 3)
        actions.wantsLayer = true
        actions.layer?.backgroundColor = NSColor(white: 0.06, alpha: 0.82).cgColor
        actions.layer?.cornerRadius = 15
        actions.alphaValue = 0
        actions.isHidden = true
        actions.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(actions)

        NSLayoutConstraint.activate([
            thumbView.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            thumbView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 7),
            thumbView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -7),
            thumbView.bottomAnchor.constraint(equalTo: timeLabel.topAnchor, constant: -4),

            timeLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 9),
            timeLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -6),
            timeLabel.heightAnchor.constraint(equalToConstant: 14),

            badgeLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            badgeLabel.centerYAnchor.constraint(equalTo: timeLabel.centerYAnchor),
            badgeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: timeLabel.trailingAnchor, constant: 4),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            badgeLabel.heightAnchor.constraint(equalToConstant: 13),

            actions.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            actions.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6)
        ])
    }

    private func showActions(_ visible: Bool) {
        if visible { actions.isHidden = false }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Motion.quick
            actions.animator().alphaValue = visible ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.card.hovering else { return }
                self.actions.isHidden = true
            }
        })
    }

    override var isSelected: Bool {
        didSet { card.isSelected = isSelected }
    }

    #if DEBUG
    func debugSetHovering(_ hovering: Bool) { card.setHovering(hovering) }
    #endif

    /// "방금 전" / "14:03" / "어제 14:03" / "8월 20일" — 파일명 대신 사람이 읽는 시간.
    private static func relativeTime(_ date: Date) -> String {
        let now = Date()
        if now.timeIntervalSince(date) < 60 { return loc("Just now", "방금 전") }
        let calendar = Calendar.current
        let time = timeFormatter.string(from: date)
        if calendar.isDateInToday(date) { return time }
        if calendar.isDateInYesterday(date) { return loc("Yesterday \(time)", "어제 \(time)") }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) { return dayFormatter.string(from: date) }
        return fullFormatter.string(from: date)
    }

    // 언어별 캐시 — 스크롤/리로드마다 DateFormatter를 새로 할당하지 않는다. (메인 스레드 전용)
    private static var cachedLanguage: AppLanguage?
    private static var cachedTimeFormatter: DateFormatter?
    private static var cachedDayFormatter: DateFormatter?
    private static var cachedFullFormatter: DateFormatter?

    private static func ensureFormatters() {
        let language = Settings.shared.appLanguage
        guard cachedLanguage != language || cachedTimeFormatter == nil else { return }
        cachedLanguage = language
        cachedTimeFormatter = makeFormatter("HH:mm", "HH:mm", language: language)
        cachedDayFormatter = makeFormatter("MMM d", "M월 d일", language: language)
        cachedFullFormatter = makeFormatter("M/d/yyyy", "yyyy. M. d.", language: language)
    }

    private static var timeFormatter: DateFormatter { ensureFormatters(); return cachedTimeFormatter! }
    private static var dayFormatter: DateFormatter { ensureFormatters(); return cachedDayFormatter! }
    private static var fullFormatter: DateFormatter { ensureFormatters(); return cachedFullFormatter! }
    private static func makeFormatter(_ en: String, _ ko: String, language: AppLanguage) -> DateFormatter {
        let f = DateFormatter()
        let korean = language == .korean
        f.locale = Locale(identifier: korean ? "ko_KR" : "en_US")
        f.dateFormat = korean ? ko : en
        return f
    }
}
