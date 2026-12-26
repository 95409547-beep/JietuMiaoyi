import Cocoa
import VisionKit

/// 管理屏幕上所有「图钉置顶贴图」窗口
@MainActor
final class PinnedImageManager {
    static let shared = PinnedImageManager()

    private var pinnedWindows: [PinnedImageWindow] = []
    var onCountChanged: (() -> Void)?

    var count: Int { pinnedWindows.count }

    private init() {}

    func pin(capture: CapturedRegionResult) {
        let win = PinnedImageWindow(capture: capture) { [weak self] closedWin in
            self?.pinnedWindows.removeAll(where: { $0 === closedWin })
            self?.onCountChanged?()
        }
        pinnedWindows.append(win)
        win.orderFrontRegardless()
        onCountChanged?()
    }

    func closeAll() {
        let list = pinnedWindows
        pinnedWindows.removeAll()
        for win in list {
            win.dismissPin()
        }
        onCountChanged?()
    }
}

/// 可自由拖拽、滚轮缩放、始终置顶（跨桌面/全屏可见）且支持实况文本划选复制的悬浮贴图窗口
final class PinnedImageWindow: NSPanel {
    private var onClosed: ((PinnedImageWindow) -> Void)?
    private var isDismissed = false
    private weak var rootView: PinnedImageContainerView?
    private let baseSize: NSSize
    private var currentZoom: CGFloat = 1.0

    init(capture: CapturedRegionResult, onClosed: @escaping (PinnedImageWindow) -> Void) {
        self.onClosed = onClosed
        self.baseSize = capture.globalScreenRect.size
        super.init(
            contentRect: capture.globalScreenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.acceptsMouseMovedEvents = true
        self.hidesOnDeactivate = false

        let content = PinnedImageContainerView(
            frame: NSRect(origin: .zero, size: capture.globalScreenRect.size),
            cgImage: capture.croppedImage,
            onClose: { [weak self] in
                self?.dismissPin()
            },
            onCloseAll: {
                Task { @MainActor in
                    PinnedImageManager.shared.closeAll()
                }
            },
            onResetZoom: { [weak self] in
                self?.applyZoom(1.0)
            }
        )
        self.rootView = content
        self.contentView = content
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, let root = rootView {
            let pt = root.convert(event.locationInWindow, from: nil)

            // 1. 优先响应右上角关闭按钮
            if root.isPointInCloseButton(pt) {
                dismissPin()
                return
            }

            // 2. 右上角移动抓手、或按住 Option 键时，任意位置直接拖走窗口
            if root.isPointInDragHandle(pt) || event.modifierFlags.contains(.option) {
                performDrag(with: event)
                return
            }

            // 3. 命中图片中的文字时，激活键盘焦点以便划选后直接 ⌘C 复制；空白处一拖即走
            if root.hasSelectableText(at: pt) {
                if !NSApp.isActive {
                    NSApp.activate(ignoringOtherApps: true)
                }
                if !isKeyWindow {
                    makeKey()
                }
                super.sendEvent(event)
                return
            } else {
                root.clearTextSelectionIfNeeded()
                performDrag(with: event)
                return
            }
        }

        if event.type == .rightMouseDown, let root = rootView {
            let pt = root.convert(event.locationInWindow, from: nil)
            // 非文字区（且当前未选中文字）弹出贴图专属右键菜单；文字区保留系统实况文本菜单
            if !root.hasSelectableText(at: pt) && !root.hasActiveTextSelection {
                root.showContextMenu(with: event)
                return
            }
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            if !isKeyWindow {
                makeKey()
            }
        }

        super.sendEvent(event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }
        let step: CGFloat = event.hasPreciseScrollingDeltas ? (delta * 0.005) : (delta * 0.08)
        let targetZoom = max(0.25, min(4.0, currentZoom * (1.0 + step)))
        applyZoom(targetZoom)
    }

    func applyZoom(_ newZoom: CGFloat) {
        let clamped = max(0.25, min(4.0, newZoom))
        let newW = max(60, (baseSize.width * clamped).rounded())
        let newH = max(44, (baseSize.height * clamped).rounded())
        guard abs(newW - frame.width) >= 1 || abs(newH - frame.height) >= 1 || abs(clamped - currentZoom) > 0.005 else {
            return
        }
        currentZoom = clamped
        let oldCenter = NSPoint(x: frame.midX, y: frame.midY)
        let newFrame = NSRect(
            x: (oldCenter.x - newW / 2).rounded(),
            y: (oldCenter.y - newH / 2).rounded(),
            width: newW,
            height: newH
        )
        setFrame(newFrame, display: true)
        rootView?.showZoomToast(percent: Int((clamped * 100).rounded()))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            if chars == "c", let root = rootView {
                if root.copySelectedTextIfAvailable() {
                    return true
                }
            }
            if chars == "w" {
                dismissPin()
                return true
            }
            if chars == "0" {
                applyZoom(1.0)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc 关闭当前激活贴图
            dismissPin()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased(), chars == "c" {
            if rootView?.copySelectedTextIfAvailable() == true {
                return
            }
        }
        super.keyDown(with: event)
    }

    func dismissPin() {
        guard !isDismissed else { return }
        isDismissed = true
        let cb = onClosed
        onClosed = nil
        self.orderOut(nil)
        self.close()
        cb?(self)
    }
}

/// 贴图主容器：高清图像 + VisionKit 实况文本划选层 + 悬停控制层（移动抓手 / 关闭按钮 / 复制提示）
@MainActor
private final class PinnedImageContainerView: NSView, ImageAnalysisOverlayViewDelegate {
    private let cgImage: CGImage
    private let nsImage: NSImage
    private let onClose: () -> Void
    private let onCloseAll: () -> Void
    private let onResetZoom: () -> Void

    private let imageView: NSImageView
    private let analysisOverlay: ImageAnalysisOverlayView
    private let chromeView: PinnedChromeOverlayView
    private var analysisTask: Task<Void, Never>?
    private var recognizedTranscript: String = ""

    private var trackingArea: NSTrackingArea?

    init(
        frame: NSRect,
        cgImage: CGImage,
        onClose: @escaping () -> Void,
        onCloseAll: @escaping () -> Void,
        onResetZoom: @escaping () -> Void
    ) {
        self.cgImage = cgImage
        self.nsImage = NSImage(cgImage: cgImage, size: frame.size)
        self.onClose = onClose
        self.onCloseAll = onCloseAll
        self.onResetZoom = onResetZoom

        self.imageView = NSImageView(frame: NSRect(origin: .zero, size: frame.size))
        self.analysisOverlay = ImageAnalysisOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        self.chromeView = PinnedChromeOverlayView(frame: NSRect(origin: .zero, size: frame.size))

        super.init(frame: frame)

        self.wantsLayer = true
        self.layer?.cornerRadius = 6.0
        self.layer?.masksToBounds = true

        imageView.image = nsImage
        imageView.imageScaling = .scaleAxesIndependently
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)

        analysisOverlay.delegate = self
        analysisOverlay.preferredInteractionTypes = [.textSelection]
        analysisOverlay.isSupplementaryInterfaceHidden = true
        analysisOverlay.autoresizingMask = [.width, .height]
        imageView.addSubview(analysisOverlay)

        chromeView.autoresizingMask = [.width, .height]
        addSubview(chromeView)

        startLiveTextAnalysis()
    }

    nonisolated func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        analysisTask?.cancel()
    }

    private func startLiveTextAnalysis() {
        guard ImageAnalyzer.isSupported else { return }
        let targetImage = cgImage
        analysisTask = Task { @MainActor [weak self] in
            let analyzer = ImageAnalyzer()
            let config = ImageAnalyzer.Configuration([.text])
            do {
                let analysis = try await analyzer.analyze(targetImage, orientation: .up, configuration: config)
                guard !Task.isCancelled, let self = self else { return }
                self.analysisOverlay.analysis = analysis
                self.recognizedTranscript = analysis.transcript
            } catch {
                // 静默降级：即使个别极小图片分析失败，也不影响正常贴图与拖拽
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseEntered(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        chromeView.updateHover(isHovering: true, point: pt)
    }

    override func mouseExited(with event: NSEvent) {
        chromeView.updateHover(isHovering: false, point: .zero)
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        chromeView.updateHover(isHovering: true, point: pt)
    }

    func isPointInCloseButton(_ point: NSPoint) -> Bool {
        chromeView.isHovering && chromeView.closeButtonRect.contains(point)
    }

    func isPointInDragHandle(_ point: NSPoint) -> Bool {
        chromeView.isHovering && chromeView.dragHandleRect.contains(point)
    }

    func hasSelectableText(at point: NSPoint) -> Bool {
        guard analysisOverlay.analysis != nil else { return false }
        let p = analysisOverlay.convert(point, from: self)
        if analysisOverlay.hasText(at: p) { return true }
        // 放宽 ±4pt 边缘容差，方便从文字首尾略微靠外处起手划选
        let offsets: [(CGFloat, CGFloat)] = [(-4, 0), (4, 0), (0, -4), (0, 4)]
        for (dx, dy) in offsets {
            if analysisOverlay.hasText(at: NSPoint(x: p.x + dx, y: p.y + dy)) {
                return true
            }
        }
        return false
    }

    var hasActiveTextSelection: Bool {
        analysisOverlay.hasActiveTextSelection
    }

    func clearTextSelectionIfNeeded() {
        if analysisOverlay.hasActiveTextSelection {
            analysisOverlay.selectedRanges = []
        }
    }

    @discardableResult
    func copySelectedTextIfAvailable() -> Bool {
        let selected = analysisOverlay.selectedText.trimmingCharacters(in: .newlines)
        guard !selected.isEmpty else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(analysisOverlay.selectedText, forType: .string)
        chromeView.showToast("已复制文字")
        return true
    }

    func showZoomToast(percent: Int) {
        chromeView.showToast("\(percent)%")
    }

    func showContextMenu(with event: NSEvent) {
        let menu = NSMenu()

        let selected = analysisOverlay.selectedText
        if !selected.isEmpty {
            let copySelItem = NSMenuItem(title: "复制选中文字", action: #selector(handleCopySelectedText), keyEquivalent: "")
            copySelItem.target = self
            menu.addItem(copySelItem)
        }

        if !recognizedTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let copyAllTextItem = NSMenuItem(title: "复制全部文字", action: #selector(handleCopyAllText), keyEquivalent: "")
            copyAllTextItem.target = self
            menu.addItem(copyAllTextItem)
        }

        let copyImageItem = NSMenuItem(title: "复制图片", action: #selector(handleCopyImage), keyEquivalent: "")
        copyImageItem.target = self
        menu.addItem(copyImageItem)

        let resetZoomItem = NSMenuItem(title: "重置大小 (100%)", action: #selector(handleResetZoom), keyEquivalent: "")
        resetZoomItem.target = self
        menu.addItem(resetZoomItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "关闭此贴图", action: #selector(handleCloseSelf), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        let closeAllItem = NSMenuItem(title: "清空全部贴图", action: #selector(handleCloseAll), keyEquivalent: "")
        closeAllItem.target = self
        menu.addItem(closeAllItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleCopySelectedText() {
        _ = copySelectedTextIfAvailable()
    }

    @objc private func handleCopyAllText() {
        let text = recognizedTranscript
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        chromeView.showToast("已复制全部文字")
    }

    @objc private func handleCopyImage() {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let pb = NSPasteboard.general
        pb.clearContents()
        if let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        } else {
            pb.writeObjects([nsImage])
        }
        chromeView.showToast("已复制图片")
    }

    @objc private func handleResetZoom() {
        onResetZoom()
    }

    @objc private func handleCloseSelf() {
        onClose()
    }

    @objc private func handleCloseAll() {
        onCloseAll()
    }
}

/// 顶层透明装饰与悬停控制视图（不拦截非按钮区域的鼠标事件，保证下方实况文本划选畅通）
private final class PinnedChromeOverlayView: NSView {
    private(set) var isHovering = false
    private var isCloseHovered = false
    private var isDragHovered = false
    private var toastText: String?
    private var toastHideWorkItem: DispatchWorkItem?

    private let buttonSize: CGFloat = 22
    private let buttonMargin: CGFloat = 7
    private let buttonGap: CGFloat = 5

    override func hitTest(_ point: NSPoint) -> NSView? {
        // 完全透传给下层，按钮点击由 PinnedImageWindow.sendEvent 统一调度
        return nil
    }

    var closeButtonRect: NSRect {
        guard bounds.width >= 36 && bounds.height >= 36 else { return .zero }
        return NSRect(
            x: bounds.maxX - buttonSize - buttonMargin,
            y: bounds.maxY - buttonSize - buttonMargin,
            width: buttonSize,
            height: buttonSize
        )
    }

    var dragHandleRect: NSRect {
        guard bounds.width >= 66 && bounds.height >= 36 else { return .zero }
        return NSRect(
            x: closeButtonRect.minX - buttonSize - buttonGap,
            y: closeButtonRect.minY,
            width: buttonSize,
            height: buttonSize
        )
    }

    func updateHover(isHovering: Bool, point: NSPoint) {
        let newClose = isHovering && closeButtonRect.contains(point)
        let newDrag = isHovering && dragHandleRect.contains(point)
        if self.isHovering != isHovering || self.isCloseHovered != newClose || self.isDragHovered != newDrag {
            self.isHovering = isHovering
            self.isCloseHovered = newClose
            self.isDragHovered = newDrag
            needsDisplay = true
        }
    }

    func showToast(_ message: String) {
        toastHideWorkItem?.cancel()
        toastText = message
        needsDisplay = true
        let work = DispatchWorkItem { [weak self] in
            self?.toastText = nil
            self?.needsDisplay = true
        }
        toastHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95, execute: work)
    }

    override func draw(_ dirtyRect: NSRect) {
        let cornerRadius: CGFloat = 6.0

        // 常态极细微边界，悬停青蓝高亮
        let borderRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: cornerRadius, yRadius: cornerRadius)
        if isHovering {
            borderPath.lineWidth = 1.8
            NSColor(calibratedRed: 0.22, green: 0.66, blue: 1.0, alpha: 0.92).setStroke()
        } else {
            borderPath.lineWidth = 1.0
            NSColor.black.withAlphaComponent(0.22).setStroke()
        }
        borderPath.stroke()

        // 悬停时显示右上角控制按钮：移动抓手 + 关闭
        if isHovering {
            if !dragHandleRect.isEmpty {
                drawCircleButton(
                    in: dragHandleRect,
                    fill: isDragHovered
                        ? NSColor(calibratedRed: 0.14, green: 0.56, blue: 0.98, alpha: 0.95)
                        : NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.15, alpha: 0.78)
                )
                drawDragIcon(in: dragHandleRect)
            }

            if !closeButtonRect.isEmpty {
                drawCircleButton(
                    in: closeButtonRect,
                    fill: isCloseHovered
                        ? NSColor(calibratedRed: 0.92, green: 0.28, blue: 0.26, alpha: 0.95)
                        : NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.15, alpha: 0.78)
                )
                drawCloseIcon(in: closeButtonRect)
            }
        }

        // 复制成功轻提示胶囊
        if let text = toastText {
            let nsText = text as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont(name: "PingFangSC-Medium", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.white
            ]
            let sz = nsText.size(withAttributes: attrs)
            let pillW = sz.width + 20
            let pillH: CGFloat = 24
            let pillRect = NSRect(
                x: (bounds.width - pillW) / 2,
                y: max(8, (bounds.height - pillH) / 2),
                width: pillW,
                height: pillH
            )
            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH / 2, yRadius: pillH / 2)
            NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.14, alpha: 0.86).setFill()
            pillPath.fill()
            NSColor.white.withAlphaComponent(0.22).setStroke()
            pillPath.lineWidth = 0.8
            pillPath.stroke()
            nsText.draw(at: NSPoint(x: pillRect.minX + 10, y: pillRect.minY + (pillH - sz.height) / 2), withAttributes: attrs)
        }
    }

    private func drawCircleButton(in rect: NSRect, fill: NSColor) {
        let circle = NSBezierPath(ovalIn: rect)
        fill.setFill()
        circle.fill()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        circle.lineWidth = 0.8
        circle.stroke()
    }

    private func drawCloseIcon(in rect: NSRect) {
        let inset: CGFloat = 6.5
        let path = NSBezierPath()
        path.lineWidth = 1.6
        path.lineCapStyle = .round
        path.move(to: NSPoint(x: rect.minX + inset, y: rect.minY + inset))
        path.line(to: NSPoint(x: rect.maxX - inset, y: rect.maxY - inset))
        path.move(to: NSPoint(x: rect.maxX - inset, y: rect.minY + inset))
        path.line(to: NSPoint(x: rect.minX + inset, y: rect.maxY - inset))
        NSColor.white.setStroke()
        path.stroke()
    }

    private func drawDragIcon(in rect: NSRect) {
        let cx = rect.midX
        let cy = rect.midY
        let arm: CGFloat = 5.0
        let path = NSBezierPath()
        path.lineWidth = 1.4
        path.lineCapStyle = .round
        // 十字移动箭头轴线
        path.move(to: NSPoint(x: cx - arm, y: cy))
        path.line(to: NSPoint(x: cx + arm, y: cy))
        path.move(to: NSPoint(x: cx, y: cy - arm))
        path.line(to: NSPoint(x: cx, y: cy + arm))
        // 四端微小箭头
        let tip: CGFloat = 2.0
        path.move(to: NSPoint(x: cx - arm + tip, y: cy - tip))
        path.line(to: NSPoint(x: cx - arm, y: cy))
        path.line(to: NSPoint(x: cx - arm + tip, y: cy + tip))

        path.move(to: NSPoint(x: cx + arm - tip, y: cy - tip))
        path.line(to: NSPoint(x: cx + arm, y: cy))
        path.line(to: NSPoint(x: cx + arm - tip, y: cy + tip))

        path.move(to: NSPoint(x: cx - tip, y: cy + arm - tip))
        path.line(to: NSPoint(x: cx, y: cy + arm))
        path.line(to: NSPoint(x: cx + tip, y: cy + arm - tip))

        path.move(to: NSPoint(x: cx - tip, y: cy - arm + tip))
        path.line(to: NSPoint(x: cx, y: cy - arm))
        path.line(to: NSPoint(x: cx + tip, y: cy - arm + tip))

        NSColor.white.setStroke()
        path.stroke()
    }
}
