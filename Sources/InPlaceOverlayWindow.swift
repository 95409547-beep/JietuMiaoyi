import Cocoa
import CoreText

/// 管理屏幕上所有原位翻译覆盖窗口
@MainActor
final class InPlaceOverlayManager {
    static let shared = InPlaceOverlayManager()

    private var overlays: [InPlaceOverlayWindow] = []
    private var globalEscMonitor: Any?
    private var localEscMonitor: Any?

    private init() {
        setupEscMonitors()
    }

    private func setupEscMonitors() {
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self = self, !self.overlays.isEmpty {
                self.closeMostRecent()
                return nil
            }
            return event
        }
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.closeMostRecent()
                }
            }
        }
    }

    func createAndTranslate(capture: CapturedRegionResult) {
        let win = InPlaceOverlayWindow(capture: capture) { [weak self] closedWin in
            self?.overlays.removeAll(where: { $0 === closedWin })
        }
        overlays.append(win)
        win.presentOverlay()
        win.runOCRAndTranslation()
    }

    func closeMostRecent() {
        guard let last = overlays.popLast() else { return }
        last.dismissOverlay()
    }

    func closeAll() {
        let list = overlays
        overlays.removeAll()
        for w in list {
            w.dismissOverlay()
        }
    }

    func closeAllForWindow(_ target: InPlaceOverlayWindow) {
        target.dismissOverlay()
    }
}

/// 渲染用块结构
struct RenderedReplacementBlock {
    let viewRect: NSRect
    let backgroundColor: NSColor
    let foregroundColor: NSColor
    let originalText: String
    let translatedText: String
    let lineCount: Int
}

/// 像素色彩边缘中位数采样器 + 前景主色对比计算
final class ImageColorSampler {
    private let width: Int
    private let height: Int
    private let pixels: [UInt8]

    init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        self.width = w
        self.height = h

        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        self.pixels = buf
    }

    func sampleColors(normalizedTopLeftRect norm: CGRect) -> (bg: NSColor, fg: NSColor) {
        let pxRect = CGRect(
            x: norm.minX * CGFloat(width),
            y: norm.minY * CGFloat(height),
            width: norm.width * CGFloat(width),
            height: norm.height * CGFloat(height)
        )

        let margin: CGFloat = 3.0
        let leftX = max(0, min(width - 1, Int((pxRect.minX - margin).rounded())))
        let rightX = max(0, min(width - 1, Int((pxRect.maxX + margin).rounded())))
        let topY = max(0, min(height - 1, Int((pxRect.minY - margin).rounded())))
        let bottomY = max(0, min(height - 1, Int((pxRect.maxY + margin).rounded())))

        var rs: [UInt8] = []
        var gs: [UInt8] = []
        var bs: [UInt8] = []

        let stepsX = max(8, min(32, (rightX - leftX) / 4))
        let stepsY = max(4, min(20, (bottomY - topY) / 4))

        func addSample(_ x: Int, _ y: Int) {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let idx = (cy * width + cx) * 4
            rs.append(pixels[idx])
            gs.append(pixels[idx + 1])
            bs.append(pixels[idx + 2])
        }

        if rightX > leftX {
            for i in 0...stepsX {
                let x = leftX + (rightX - leftX) * i / stepsX
                addSample(x, topY)
                addSample(x, bottomY)
            }
        }
        if bottomY > topY {
            for j in 0...stepsY {
                let y = topY + (bottomY - topY) * j / stepsY
                addSample(leftX, y)
                addSample(rightX, y)
            }
        }

        if rs.isEmpty {
            addSample(Int(pxRect.midX), topY)
        }

        rs.sort()
        gs.sort()
        bs.sort()
        let mid = rs.count / 2
        let r = CGFloat(rs[mid]) / 255.0
        let g = CGFloat(gs[mid]) / 255.0
        let b = CGFloat(bs[mid]) / 255.0

        let bg = NSColor(srgbRed: r, green: g, blue: b, alpha: 0.985)
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b

        let fg: NSColor
        if luminance > 0.54 {
            fg = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.13, alpha: 1.0)
        } else {
            fg = NSColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
        }
        return (bg, fg)
    }
}

/// 现代毛玻璃灵动悬浮原位覆盖窗口
/// 关键架构：主体覆盖画布与右上角工具条拆分为父/子双面板，确保：
/// 1. 点击「穿透」时仅画布穿透，工具条始终保持可点击（无需辅助功能权限即可随时取消穿透或关闭）
/// 2. 无论选区多小、贴哪条屏幕边缘，工具条自动钳位在可见屏幕内绝不被裁切
final class InPlaceOverlayWindow: NSPanel {
    private let capture: CapturedRegionResult
    private let onCloseCallback: (InPlaceOverlayWindow) -> Void

    private var rootView: OverlayHoverContainerView!
    private var canvasView: OverlayImageCanvasView!
    private var toolbarPanel: NSPanel!
    private var toolbarHoverView: OverlayHoverContainerView!
    private var toolbarContainer: GlassToolbarCapsuleView!

    private var spinner: NSProgressIndicator!
    private var statusBadge: NSTextField!
    private var divider1: NSView!

    private var compareBtn: ModernPillButton!
    private var copyBtn: ModernPillButton!
    private var passThroughBtn: ModernPillButton!
    private var closeBtn: ModernPillButton!

    private var translationTask: Task<Void, Never>?
    private var autoDimWorkItem: DispatchWorkItem?
    private var allTranslatedText: String = ""
    private var isClickThrough: Bool = false
    private var isTranslatingDone: Bool = false
    private var isDismissed: Bool = false

    static let barWidth: CGFloat = 258.0
    static let barHeight: CGFloat = 30.0
    private static let toolbarShadowPad: CGFloat = 10.0

    init(capture: CapturedRegionResult, onClose: @escaping (InPlaceOverlayWindow) -> Void) {
        self.capture = capture
        self.onCloseCallback = onClose

        super.init(
            contentRect: capture.globalScreenRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .statusBar
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.acceptsMouseMovedEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false

        setupCanvasUI()
        setupFloatingToolbarPanel()
    }

    override var canBecomeKey: Bool { false }

    func presentOverlay() {
        self.orderFrontRegardless()
        self.addChildWindow(toolbarPanel, ordered: .above)
        toolbarPanel.orderFrontRegardless()
    }

    private func setupCanvasUI() {
        let size = capture.globalScreenRect.size
        rootView = OverlayHoverContainerView(frame: NSRect(origin: .zero, size: size))
        rootView.onHoverStateChanged = { [weak self] _ in
            self?.refreshToolbarOpacity()
        }
        self.contentView = rootView

        canvasView = OverlayImageCanvasView(frame: NSRect(origin: .zero, size: size), cgImage: capture.croppedImage)
        canvasView.isLoading = true
        rootView.addSubview(canvasView)
    }

    private func setupFloatingToolbarPanel() {
        let pad = Self.toolbarShadowPad
        let bw = Self.barWidth
        let bh = Self.barHeight
        let panelW = bw + pad * 2
        let panelH = bh + pad * 2

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(capture.globalScreenRect) }) ?? NSScreen.main
        let visFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let screenFrame = screen?.frame ?? visFrame

        // 水平位置：优先右对齐选区，并严格钳位在屏幕可见区域内
        let desiredBarX = capture.globalScreenRect.maxX - bw
        let clampedBarX = max(visFrame.minX + 8, min(desiredBarX, visFrame.maxX - bw - 8))

        // 垂直位置：优先贴在选区上方外侧 6pt，空间不足则置于选区内部顶部
        let gap: CGFloat = 6
        let clampedBarY: CGFloat
        if capture.globalScreenRect.maxY + gap + bh <= screenFrame.maxY - 6 {
            clampedBarY = capture.globalScreenRect.maxY + gap
        } else {
            clampedBarY = max(visFrame.minY + 8, capture.globalScreenRect.maxY - bh - 6)
        }

        let panelRect = NSRect(x: clampedBarX - pad, y: clampedBarY - pad, width: panelW, height: panelH)
        toolbarPanel = NSPanel(
            contentRect: panelRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        toolbarPanel.level = .statusBar
        toolbarPanel.isOpaque = false
        toolbarPanel.backgroundColor = .clear
        toolbarPanel.hasShadow = false
        toolbarPanel.acceptsMouseMovedEvents = true
        toolbarPanel.ignoresMouseEvents = false
        toolbarPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        toolbarPanel.isReleasedWhenClosed = false

        toolbarHoverView = OverlayHoverContainerView(frame: NSRect(origin: .zero, size: panelRect.size))
        toolbarHoverView.onHoverStateChanged = { [weak self] _ in
            self?.refreshToolbarOpacity()
        }
        toolbarPanel.contentView = toolbarHoverView

        toolbarContainer = GlassToolbarCapsuleView(frame: NSRect(x: pad, y: pad, width: bw, height: bh))
        toolbarHoverView.addSubview(toolbarContainer)

        // 加载态组件
        spinner = NSProgressIndicator(frame: NSRect(x: 13, y: 7, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.appearance = NSAppearance(named: .vibrantDark)
        spinner.startAnimation(nil)
        toolbarContainer.contentHolder.addSubview(spinner)

        statusBadge = NSTextField(labelWithString: "正在秒译…")
        statusBadge.font = NSFont(name: "PingFangSC-Medium", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusBadge.textColor = NSColor.white.withAlphaComponent(0.92)
        statusBadge.frame = NSRect(x: 34, y: 6, width: 146, height: 18)
        toolbarContainer.contentHolder.addSubview(statusBadge)

        let btnY: CGFloat = 3.5
        let btnH: CGFloat = 23.0

        compareBtn = ModernPillButton(
            frame: NSRect(x: 5, y: btnY, width: 58, height: btnH),
            title: "原文",
            icon: .eye,
            isHoldMode: true
        )
        compareBtn.toolTip = "按住透视对比原图，松开恢复译文"
        compareBtn.isHidden = true
        compareBtn.onHoldChanged = { [weak self] holding in
            self?.canvasView.showOriginalOnly = holding
        }
        toolbarContainer.contentHolder.addSubview(compareBtn)

        copyBtn = ModernPillButton(
            frame: NSRect(x: 65, y: btnY, width: 58, height: btnH),
            title: "复制",
            icon: .copy
        )
        copyBtn.toolTip = "复制全部译文到剪贴板"
        copyBtn.isHidden = true
        copyBtn.onClick = { [weak self] in
            self?.handleCopy()
        }
        toolbarContainer.contentHolder.addSubview(copyBtn)

        passThroughBtn = ModernPillButton(
            frame: NSRect(x: 125, y: btnY, width: 58, height: btnH),
            title: "穿透",
            icon: .passthrough
        )
        passThroughBtn.toolTip = "切换画布鼠标穿透（工具条始终可点，随时取消穿透或关闭）"
        passThroughBtn.isHidden = true
        passThroughBtn.onClick = { [weak self] in
            self?.handleTogglePassThrough()
        }
        toolbarContainer.contentHolder.addSubview(passThroughBtn)

        divider1 = NSView(frame: NSRect(x: 188, y: 9, width: 1, height: 12))
        divider1.wantsLayer = true
        divider1.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        toolbarContainer.contentHolder.addSubview(divider1)

        closeBtn = ModernPillButton(
            frame: NSRect(x: 194, y: btnY, width: 59, height: btnH),
            title: "关闭",
            icon: .close,
            isDestructiveHover: true
        )
        closeBtn.toolTip = "关闭翻译覆盖层（快捷键 Esc 或右键点击）"
        closeBtn.onClick = { [weak self] in
            self?.handleDismissOverlay()
        }
        toolbarContainer.contentHolder.addSubview(closeBtn)
    }

    private func refreshToolbarOpacity() {
        guard isTranslatingDone else { return }
        autoDimWorkItem?.cancel()
        let hovered = (rootView.isMouseInside && !isClickThrough) || toolbarHoverView.isMouseInside
        let restingAlpha: CGFloat = isClickThrough ? 0.36 : 0.42
        let targetAlpha: CGFloat = hovered ? 1.0 : restingAlpha

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            toolbarContainer.animator().alphaValue = targetAlpha
        }
    }

    private func scheduleToolbarAutoDim() {
        autoDimWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isTranslatingDone else { return }
            let hovered = (self.rootView.isMouseInside && !self.isClickThrough) || self.toolbarHoverView.isMouseInside
            guard !hovered else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.35
                self.toolbarContainer.animator().alphaValue = self.isClickThrough ? 0.36 : 0.42
            }
        }
        autoDimWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    func runOCRAndTranslation() {
        let cgImg = capture.croppedImage
        let imgViewSize = capture.globalScreenRect.size
        let targetLang = MultiSourceTranslator.currentTargetLanguage

        translationTask = Task { @MainActor in
            do {
                let blocks = try await OCRAndParagraphEngine.recognizeBlocks(in: cgImg, targetLang: targetLang)
                if Task.isCancelled { return }

                guard !blocks.isEmpty else {
                    self.spinner.stopAnimation(nil)
                    self.spinner.isHidden = true
                    self.canvasView.isLoading = false
                    self.statusBadge.frame = NSRect(x: 14, y: 6, width: 168, height: 18)
                    self.statusBadge.stringValue = "未检测到可翻译文字"
                    self.statusBadge.textColor = .systemYellow
                    return
                }

                self.statusBadge.stringValue = "正在秒译 \(blocks.count) 处…"
                let originals = blocks.map { $0.originalText }
                let translatedList = try await MultiSourceTranslator.translateBlocks(originals, targetLang: targetLang)
                if Task.isCancelled { return }

                let sampler = ImageColorSampler(cgImage: cgImg)
                var rendered: [RenderedReplacementBlock] = []
                var copyLines: [String] = []

                for (i, blk) in blocks.enumerated() {
                    let trans = (i < translatedList.count ? translatedList[i] : blk.originalText)
                    copyLines.append(trans)

                    let norm = blk.normalizedTopLeftRect
                    let viewRect = NSRect(
                        x: norm.origin.x * imgViewSize.width,
                        y: norm.origin.y * imgViewSize.height,
                        width: norm.width * imgViewSize.width,
                        height: norm.height * imgViewSize.height
                    )
                    let colors = sampler?.sampleColors(normalizedTopLeftRect: norm) ?? (
                        bg: NSColor.white.withAlphaComponent(0.97),
                        fg: NSColor.black
                    )

                    rendered.append(
                        RenderedReplacementBlock(
                            viewRect: viewRect,
                            backgroundColor: colors.bg,
                            foregroundColor: colors.fg,
                            originalText: blk.originalText,
                            translatedText: trans,
                            lineCount: blk.lineCount
                        )
                    )
                }

                self.allTranslatedText = copyLines.joined(separator: "\n")
                self.canvasView.isLoading = false
                self.canvasView.updateRenderedBlocks(rendered)

                let extraBottom = self.canvasView.requiredExtraBottomHeight
                if extraBottom > 1 {
                    let screen = NSScreen.screens.first(where: { $0.frame.intersects(self.frame) }) ?? NSScreen.main
                    let minAllowedY = screen?.visibleFrame.minY ?? 0
                    let safeExpand = min(extraBottom, max(0, self.frame.minY - minAllowedY))
                    if safeExpand > 1 {
                        // 向下扩展父窗口时保持独立工具条位置不变
                        let savedToolbarFrame = self.toolbarPanel.frame
                        var winFrame = self.frame
                        winFrame.origin.y -= safeExpand
                        winFrame.size.height += safeExpand
                        self.setFrame(winFrame, display: true)
                        self.rootView.frame = NSRect(origin: .zero, size: winFrame.size)
                        self.canvasView.frame = NSRect(origin: .zero, size: winFrame.size)
                        self.toolbarPanel.setFrame(savedToolbarFrame, display: true)
                    }
                }

                self.spinner.stopAnimation(nil)
                self.spinner.isHidden = true
                self.statusBadge.isHidden = true
                self.compareBtn.isHidden = false
                self.copyBtn.isHidden = false
                self.passThroughBtn.isHidden = false
                self.isTranslatingDone = true
                self.scheduleToolbarAutoDim()
            } catch {
                if !Task.isCancelled {
                    self.spinner.stopAnimation(nil)
                    self.spinner.isHidden = true
                    self.canvasView.isLoading = false
                    self.statusBadge.frame = NSRect(x: 14, y: 6, width: 168, height: 18)
                    self.statusBadge.stringValue = "网络繁忙，请重试"
                    self.statusBadge.textColor = .systemOrange
                }
            }
        }
    }

    private func handleCopy() {
        guard !allTranslatedText.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(allTranslatedText, forType: .string)
        let emerald = NSColor(calibratedRed: 0.30, green: 0.92, blue: 0.56, alpha: 1.0)
        copyBtn.updateDisplay(title: "已复制", icon: .check, accent: emerald)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyBtn.updateDisplay(title: "复制", icon: .copy, accent: nil)
        }
    }

    private func handleTogglePassThrough() {
        isClickThrough.toggle()
        // 仅画布窗口开启穿透，工具条子面板始终保持可交互
        self.ignoresMouseEvents = isClickThrough
        if isClickThrough {
            self.alphaValue = 0.95
            let sky = NSColor(calibratedRed: 0.45, green: 0.82, blue: 1.0, alpha: 1.0)
            passThroughBtn.updateDisplay(title: "已穿", icon: .passthrough, accent: sky, activeHighlight: true)
            scheduleToolbarAutoDim()
        } else {
            self.alphaValue = 1.0
            passThroughBtn.updateDisplay(title: "穿透", icon: .passthrough, accent: nil, activeHighlight: false)
            refreshToolbarOpacity()
        }
    }

    @objc fileprivate func handleDismissOverlay() {
        InPlaceOverlayManager.shared.closeAllForWindow(self)
    }

    func dismissOverlay() {
        guard !isDismissed else { return }
        isDismissed = true
        autoDimWorkItem?.cancel()
        translationTask?.cancel()
        translationTask = nil
        self.removeChildWindow(toolbarPanel)
        toolbarPanel.orderOut(nil)
        toolbarPanel.close()
        self.orderOut(nil)
        self.close()
        onCloseCallback(self)
    }
}

/// 羽化无痕融合原位中文画布（带排版结果缓存，避免悬停/切换重绘重复测算字宽）
final class OverlayImageCanvasView: NSView {
    override var isFlipped: Bool { true }

    private struct BlockLayout {
        let featherOuterRect: NSRect
        let backgroundRect: NSRect
        let textRect: NSRect
        let attributes: [NSAttributedString.Key: Any]
    }

    private let originalImage: NSImage
    private let originalCanvasSize: NSSize
    private var cachedLayouts: [(block: RenderedReplacementBlock, layout: BlockLayout)] = []
    private(set) var requiredExtraBottomHeight: CGFloat = 0

    var isLoading: Bool = false {
        didSet { needsDisplay = true }
    }

    var showOriginalOnly: Bool = false {
        didSet {
            if oldValue != showOriginalOnly {
                needsDisplay = true
            }
        }
    }

    init(frame: NSRect, cgImage: CGImage) {
        self.originalImage = NSImage(cgImage: cgImage, size: frame.size)
        self.originalCanvasSize = frame.size
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func rightMouseDown(with event: NSEvent) {
        if let overlayWin = self.window as? InPlaceOverlayWindow {
            overlayWin.handleDismissOverlay()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            (self.window as? InPlaceOverlayWindow)?.handleDismissOverlay()
        } else if event.modifierFlags.contains(.command) {
            self.window?.performDrag(with: event)
        }
    }

    func updateRenderedBlocks(_ newBlocks: [RenderedReplacementBlock]) {
        var maxBottom: CGFloat = originalCanvasSize.height
        var pairs: [(RenderedReplacementBlock, BlockLayout)] = []
        pairs.reserveCapacity(newBlocks.count)

        for blk in newBlocks {
            let layout = computeBlockLayout(for: blk)
            pairs.append((blk, layout))
            if layout.backgroundRect.maxY > maxBottom {
                maxBottom = layout.backgroundRect.maxY
            }
        }
        self.cachedLayouts = pairs
        self.requiredExtraBottomHeight = max(0, ceil(maxBottom - originalCanvasSize.height))
        needsDisplay = true
    }

    private func computeBlockLayout(for blk: RenderedReplacementBlock) -> BlockLayout {
        let rawRect = blk.viewRect
        let padX: CGFloat = 3.5
        let padY: CGFloat = 2.5
        let estimatedLineH = rawRect.height / CGFloat(max(1, blk.lineCount))
        let maxFont = min(32.0, max(11.5, estimatedLineH * 0.84))
        let minFont: CGFloat = 10.5

        let isHeading = (blk.lineCount == 1 && maxFont >= 17.5)
        let fontName = isHeading ? "PingFangSC-Semibold" : "PingFangSC-Medium"

        let targetWidth = max(26.0, rawRect.width + padX * 1.4)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping
        paragraphStyle.lineSpacing = isHeading ? 1.0 : 2.0
        paragraphStyle.alignment = .left

        var chosenFont = NSFont.systemFont(ofSize: maxFont, weight: isHeading ? .semibold : .medium)
        var measuredRect = CGRect.zero
        var fontSize = maxFont

        while fontSize >= minFont {
            let font = NSFont(name: fontName, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize, weight: isHeading ? .semibold : .medium)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: blk.foregroundColor,
                .paragraphStyle: paragraphStyle
            ]
            let bound = (blk.translatedText as NSString).boundingRect(
                with: NSSize(width: targetWidth, height: 4000),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs
            )
            chosenFont = font
            measuredRect = bound
            if bound.height <= rawRect.height + padY * 2.0 {
                break
            }
            fontSize -= 0.75
        }

        let finalTextH = ceil(measuredRect.height)
        let finalBoxW = max(rawRect.width + padX * 2, min(targetWidth + padX * 2, ceil(measuredRect.width) + padX * 2))
        let finalBoxH = max(rawRect.height + padY * 2, finalTextH + padY * 2)

        let bgRect = NSRect(
            x: max(0, rawRect.minX - padX),
            y: max(0, rawRect.minY - padY),
            width: min(originalCanvasSize.width - max(0, rawRect.minX - padX), finalBoxW),
            height: finalBoxH
        )
        let outerRect = bgRect.insetBy(dx: -1.8, dy: -1.5).intersection(NSRect(x: 0, y: 0, width: originalCanvasSize.width, height: max(originalCanvasSize.height, bgRect.maxY + 4)))

        let textOffsetY = bgRect.minY + max(padY, (bgRect.height - finalTextH) / 2.0)
        let textDrawRect = NSRect(
            x: bgRect.minX + padX,
            y: textOffsetY,
            width: max(12, bgRect.width - padX * 2),
            height: finalTextH + 2
        )

        let finalAttrs: [NSAttributedString.Key: Any] = [
            .font: chosenFont,
            .foregroundColor: blk.foregroundColor,
            .paragraphStyle: paragraphStyle
        ]
        return BlockLayout(featherOuterRect: outerRect, backgroundRect: bgRect, textRect: textDrawRect, attributes: finalAttrs)
    }

    override func draw(_ dirtyRect: NSRect) {
        let clip = NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4)
        NSGraphicsContext.saveGraphicsState()
        clip.addClip()
        originalImage.draw(in: NSRect(origin: .zero, size: originalCanvasSize))
        NSGraphicsContext.restoreGraphicsState()

        if !showOriginalOnly {
            for (blk, layout) in cachedLayouts {
                let outerPatch = NSBezierPath(roundedRect: layout.featherOuterRect, xRadius: 5.5, yRadius: 5.5)
                blk.backgroundColor.withAlphaComponent(0.45).setFill()
                outerPatch.fill()

                let innerPatch = NSBezierPath(roundedRect: layout.backgroundRect, xRadius: 4.0, yRadius: 4.0)
                blk.backgroundColor.setFill()
                innerPatch.fill()
            }

            for (blk, layout) in cachedLayouts {
                (blk.translatedText as NSString).draw(
                    with: layout.textRect,
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: layout.attributes
                )
            }
        }

        let borderRect = bounds.insetBy(dx: 0.6, dy: 0.6)
        let borderPath = NSBezierPath(roundedRect: borderRect, xRadius: 4, yRadius: 4)
        if isLoading {
            borderPath.lineWidth = 1.6
            NSColor(calibratedRed: 0.22, green: 0.68, blue: 1.0, alpha: 0.85).setStroke()
        } else {
            borderPath.lineWidth = 0.8
            NSColor(calibratedRed: 0.25, green: 0.72, blue: 1.0, alpha: 0.28).setStroke()
        }
        borderPath.stroke()
    }
}
