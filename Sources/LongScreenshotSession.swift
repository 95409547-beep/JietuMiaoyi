import Cocoa
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - 长截图会话控制器

@MainActor
final class LongScreenshotSessionManager {
    static let shared = LongScreenshotSessionManager()

    enum SessionStatus {
        case waitingScroll
        case stitched(height: Int, frames: Int)
        case scrollTooFast
        case reachedLimit(height: Int)
    }

    private var stitcher: LongScreenshotStitcher?
    private var captureRectGlobal: NSRect = .zero
    private var captureLocalTopLeft: CGRect = .zero
    private var targetScreen: NSScreen?
    private var scaleFactor: CGFloat = 2.0

    private var cachedFilter: SCContentFilter?
    private var cachedConfig: SCStreamConfiguration?
    private var captureTimer: Timer?
    private var warningResetWorkItem: DispatchWorkItem?
    private var isCapturingFrame = false
    private var isActive = false
    private var isFinishing = false

    private var lastKnownHeight: Int = 0
    private var lastKnownFrames: Int = 1

    private var borderWindow: LongScreenshotBorderWindow?
    private var controlWindow: LongScreenshotControlWindow?
    private var previewWindow: LongScreenshotPreviewWindow?
    private var localKeyMonitor: Any?

    var isRunning: Bool { isActive }

    private init() {}

    func start(initialCapture: CapturedRegionResult) {
        stopSession()

        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(initialCapture.globalScreenRect) }) ?? NSScreen.main else {
            return
        }

        self.isActive = true
        self.isFinishing = false
        self.targetScreen = screen
        self.captureRectGlobal = initialCapture.globalScreenRect
        self.scaleFactor = initialCapture.scaleFactor

        let localX = initialCapture.globalScreenRect.origin.x - screen.frame.origin.x
        let localTopY = screen.frame.maxY - initialCapture.globalScreenRect.maxY
        self.captureLocalTopLeft = CGRect(
            x: localX,
            y: localTopY,
            width: initialCapture.globalScreenRect.width,
            height: initialCapture.globalScreenRect.height
        )

        let engine = LongScreenshotStitcher(initialFrame: initialCapture.croppedImage)
        self.stitcher = engine
        self.lastKnownHeight = engine.frameHeight
        self.lastKnownFrames = 1

        // 1. 边框指示窗口（点击穿透 + sharingType = .none）
        let borderWin = LongScreenshotBorderWindow(targetRect: initialCapture.globalScreenRect)
        borderWin.orderFrontRegardless()
        self.borderWindow = borderWin

        // 2. 迷你实时长图预览窗（紧贴选区外侧）
        if let previewRect = computePreviewRect(for: initialCapture.globalScreenRect, in: screen.visibleFrame) {
            let prevWin = LongScreenshotPreviewWindow(frame: previewRect)
            prevWin.orderFrontRegardless()
            self.previewWindow = prevWin
            Task { @MainActor [weak self, weak prevWin] in
                guard let cg = await engine.makePreviewCGImage(), self?.isActive == true else { return }
                let nsImg = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                prevWin?.updatePreview(image: nsImg, widthPx: engine.frameWidth, heightPx: engine.frameHeight)
            }
        }

        // 3. 悬浮黑晶磨砂控制条
        let ctrlWin = LongScreenshotControlWindow(
            anchorRect: initialCapture.globalScreenRect,
            screenFrame: screen.visibleFrame,
            onCopy: { [weak self] in self?.finishAndCopy() },
            onSave: { [weak self] in self?.finishAndSave() },
            onPin: { [weak self] in self?.finishAndPin() },
            onCancel: { [weak self] in self?.stopSession() }
        )
        ctrlWin.updateStatus(.waitingScroll, widthPx: engine.frameWidth, heightPx: engine.frameHeight)
        ctrlWin.orderFrontRegardless()
        self.controlWindow = ctrlWin

        // 监听应用内 Esc / Enter（注：目标 App 在前台时，可再次按截图快捷键或点击控制条完成/退出）
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.isActive else { return event }
            if event.keyCode == 53 { // Esc
                self.stopSession()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Enter
                self.finishAndCopy()
                return nil
            }
            return event
        }

        // 4. 异步初始化 ScreenCaptureKit Filter（排除本应用窗口）并启动定时采样
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        let screenSize = screen.frame.size
        let scale = screen.backingScaleFactor
        let anchor = initialCapture.globalScreenRect

        Task { @MainActor [weak self] in
            guard let self = self, self.isActive else { return }
            do {
                let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard self.isActive else { return }
                guard let scDisplay = shareable.displays.first(where: { $0.displayID == displayID }) ?? shareable.displays.first else {
                    self.stopSession()
                    LongScreenshotToastWindow.show(message: "未检测到目标显示器，长截图已退出", near: anchor)
                    return
                }
                let myPID = ProcessInfo.processInfo.processIdentifier
                let excludedApps = shareable.applications.filter { $0.processID == myPID }
                let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

                let config = SCStreamConfiguration()
                config.width = max(1, Int((screenSize.width * scale).rounded()))
                config.height = max(1, Int((screenSize.height * scale).rounded()))
                config.showsCursor = false
                config.capturesAudio = false

                self.cachedFilter = filter
                self.cachedConfig = config
                self.startCaptureLoop()
            } catch {
                self.stopSession()
                LongScreenshotToastWindow.show(message: "长截图初始化失败，请检查录屏权限", near: anchor)
            }
        }
    }

    func stopSession() {
        isActive = false
        isFinishing = false
        captureTimer?.invalidate()
        captureTimer = nil
        warningResetWorkItem?.cancel()
        warningResetWorkItem = nil
        isCapturingFrame = false
        cachedFilter = nil
        cachedConfig = nil
        stitcher = nil

        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }

        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil

        controlWindow?.orderOut(nil)
        controlWindow?.close()
        controlWindow = nil

        previewWindow?.orderOut(nil)
        previewWindow?.close()
        previewWindow = nil
    }

    private func startCaptureLoop() {
        captureTimer?.invalidate()
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.captureAndStitchOneFrame()
            }
        }
    }

    private func captureAndStitchOneFrame() async {
        guard isActive,
              !isFinishing,
              !isCapturingFrame,
              let filter = cachedFilter,
              let config = cachedConfig,
              let screen = targetScreen,
              let engine = stitcher else {
            return
        }

        isCapturingFrame = true
        defer { isCapturingFrame = false }

        do {
            let fullImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard isActive, !isFinishing else { return }

            let actualScaleX = CGFloat(fullImage.width) / screen.frame.width
            let actualScaleY = CGFloat(fullImage.height) / screen.frame.height

            let cropX = (captureLocalTopLeft.origin.x * actualScaleX).rounded(.down)
            let cropY = (captureLocalTopLeft.origin.y * actualScaleY).rounded(.down)
            let pixelRect = CGRect(
                x: max(0, min(cropX, CGFloat(fullImage.width - engine.frameWidth))),
                y: max(0, min(cropY, CGFloat(fullImage.height - engine.frameHeight))),
                width: CGFloat(engine.frameWidth),
                height: CGFloat(engine.frameHeight)
            ).intersection(CGRect(x: 0, y: 0, width: fullImage.width, height: fullImage.height))

            guard Int(pixelRect.width) == engine.frameWidth,
                  Int(pixelRect.height) == engine.frameHeight,
                  let cropped = fullImage.materializedCropping(to: pixelRect) else {
                return
            }

            // actor 隔离调用：天然串行，后台线程执行计算，与结束合成零数据竞争
            let status = await engine.append(frame: cropped)
            guard isActive, !isFinishing else { return }

            switch status {
            case .appended(_, let totalH, let count):
                warningResetWorkItem?.cancel()
                warningResetWorkItem = nil
                lastKnownHeight = totalH
                lastKnownFrames = count
                borderWindow?.flashStitchSuccess()
                controlWindow?.updateStatus(.stitched(height: totalH, frames: count), widthPx: engine.frameWidth, heightPx: totalH)
                if let previewCG = await engine.makePreviewCGImage(), isActive, !isFinishing {
                    let previewImg = NSImage(cgImage: previewCG, size: NSSize(width: previewCG.width, height: previewCG.height))
                    previewWindow?.updatePreview(image: previewImg, widthPx: engine.frameWidth, heightPx: totalH)
                }
            case .noChange:
                break
            case .scrollTooFastOrReversed:
                controlWindow?.updateStatus(.scrollTooFast, widthPx: engine.frameWidth, heightPx: lastKnownHeight)
                scheduleWarningRecovery(widthPx: engine.frameWidth)
            case .reachedMaxHeight(let totalH):
                warningResetWorkItem?.cancel()
                lastKnownHeight = totalH
                controlWindow?.updateStatus(.reachedLimit(height: totalH), widthPx: engine.frameWidth, heightPx: totalH)
                captureTimer?.invalidate()
                captureTimer = nil
            }
        } catch {
            // 单帧偶发失败静默跳过，等待下一次采样
        }
    }

    /// 滚动过快警告在 1.8 秒后自动恢复正常状态文案，避免停下来后一直卡在橙色警告态
    private func scheduleWarningRecovery(widthPx: Int) {
        warningResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isActive, !self.isFinishing else { return }
            if self.lastKnownFrames > 1 {
                self.controlWindow?.updateStatus(
                    .stitched(height: self.lastKnownHeight, frames: self.lastKnownFrames),
                    widthPx: widthPx,
                    heightPx: self.lastKnownHeight
                )
            } else {
                self.controlWindow?.updateStatus(.waitingScroll, widthPx: widthPx, heightPx: self.lastKnownHeight)
            }
        }
        warningResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    // MARK: - 完成输出动作（先停采样再通过 actor 安全合成）

    private func finishAndCopy() {
        guard isActive, !isFinishing, let engine = stitcher else { return }
        isFinishing = true
        captureTimer?.invalidate()
        captureTimer = nil

        let scale = scaleFactor
        let anchor = captureRectGlobal

        Task { @MainActor [weak self] in
            let finalImage = await engine.composeFinalImage()
            self?.stopSession()
            guard let finalImage else { return }

            let rep = NSBitmapImageRep(cgImage: finalImage)
            let pb = NSPasteboard.general
            pb.clearContents()
            if let png = rep.representation(using: .png, properties: [:]) {
                pb.setData(png, forType: .png)
            } else {
                let ptSize = NSSize(width: CGFloat(finalImage.width) / scale, height: CGFloat(finalImage.height) / scale)
                pb.writeObjects([NSImage(cgImage: finalImage, size: ptSize)])
            }

            LongScreenshotToastWindow.show(
                message: "已复制长截图（\(finalImage.width) × \(finalImage.height) px）",
                near: anchor
            )
        }
    }

    private func finishAndSave() {
        guard isActive, !isFinishing, let engine = stitcher else { return }
        isFinishing = true
        captureTimer?.invalidate()
        captureTimer = nil

        let anchor = captureRectGlobal

        Task { @MainActor [weak self] in
            let finalImage = await engine.composeFinalImage()
            self?.stopSession()
            guard let finalImage else { return }

            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd_HHmmss"
            let defaultName = "截图秒译_长图_\(formatter.string(from: Date())).png"

            let panel = NSSavePanel()
            panel.title = "保存长截图"
            panel.nameFieldStringValue = defaultName
            panel.allowedContentTypes = [.png]
            panel.canCreateDirectories = true

            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK, let url = panel.url {
                let rep = NSBitmapImageRep(cgImage: finalImage)
                if let png = rep.representation(using: .png, properties: [:]) {
                    do {
                        try png.write(to: url)
                        LongScreenshotToastWindow.show(message: "长截图已保存", near: anchor)
                    } catch {
                        LongScreenshotToastWindow.show(message: "保存失败：\(error.localizedDescription)", near: anchor)
                    }
                }
            }
        }
    }

    private func finishAndPin() {
        guard isActive, !isFinishing, let engine = stitcher else { return }
        isFinishing = true
        captureTimer?.invalidate()
        captureTimer = nil

        let scale = scaleFactor
        let screen = targetScreen ?? NSScreen.main
        let anchor = captureRectGlobal

        Task { @MainActor [weak self] in
            let finalImage = await engine.composeFinalImage()
            self?.stopSession()
            guard let finalImage else { return }

            let naturalW = CGFloat(finalImage.width) / scale
            let naturalH = CGFloat(finalImage.height) / scale
            let visFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let maxW = visFrame.width * 0.78
            let maxH = visFrame.height * 0.82
            let fitScale = min(1.0, min(maxW / max(1, naturalW), maxH / max(1, naturalH)))
            let winW = max(120, (naturalW * fitScale).rounded())
            let winH = max(80, (naturalH * fitScale).rounded())

            let originX = max(visFrame.minX + 16, min(anchor.midX - winW / 2, visFrame.maxX - winW - 16))
            let originY = max(visFrame.minY + 16, min(anchor.midY - winH / 2, visFrame.maxY - winH - 16))

            let result = CapturedRegionResult(
                croppedImage: finalImage,
                globalScreenRect: NSRect(x: originX, y: originY, width: winW, height: winH),
                scaleFactor: scale,
                action: .pin
            )
            PinnedImageManager.shared.pin(capture: result)
        }
    }

    private func computePreviewRect(for targetRect: NSRect, in visibleFrame: NSRect) -> NSRect? {
        let previewW: CGFloat = 136
        let gap: CGFloat = 12
        let maxH = min(max(240, targetRect.height), visibleFrame.height * 0.72)
        let y = max(visibleFrame.minY + 16, min(targetRect.maxY - maxH, visibleFrame.maxY - maxH - 16))

        if targetRect.maxX + gap + previewW <= visibleFrame.maxX - 8 {
            return NSRect(x: targetRect.maxX + gap, y: y, width: previewW, height: maxH)
        } else if targetRect.minX - gap - previewW >= visibleFrame.minX + 8 {
            return NSRect(x: targetRect.minX - gap - previewW, y: y, width: previewW, height: maxH)
        }
        return nil
    }
}

// MARK: - 1. 点击穿透录制边框窗口

private final class LongScreenshotBorderWindow: NSPanel {
    private let borderView: LongScreenshotBorderView

    init(targetRect: NSRect) {
        let pad: CGFloat = 4
        let frame = targetRect.insetBy(dx: -pad, dy: -pad)
        self.borderView = LongScreenshotBorderView(frame: NSRect(origin: .zero, size: frame.size), pad: pad)

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.sharingType = .none
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.contentView = borderView
    }

    func flashStitchSuccess() {
        borderView.triggerSuccessPulse()
    }
}

private final class LongScreenshotBorderView: NSView {
    private let pad: CGFloat
    private var isFlashingGreen = false
    private var flashWorkItem: DispatchWorkItem?

    init(frame: NSRect, pad: CGFloat) {
        self.pad = pad
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    func triggerSuccessPulse() {
        isFlashingGreen = true
        needsDisplay = true
        flashWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.isFlashingGreen = false
            self?.needsDisplay = true
        }
        flashWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: item)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: pad - 1.5, dy: pad - 1.5)
        let primaryColor = isFlashingGreen
            ? NSColor(calibratedRed: 0.18, green: 0.84, blue: 0.52, alpha: 0.95)
            : NSColor(calibratedRed: 0.16, green: 0.62, blue: 1.0, alpha: 0.92)

        let outer = NSBezierPath(roundedRect: rect.insetBy(dx: -1.0, dy: -1.0), xRadius: 5, yRadius: 5)
        outer.lineWidth = 3.0
        primaryColor.withAlphaComponent(0.35).setStroke()
        outer.stroke()

        let inner = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        inner.lineWidth = 2.0
        let dash: [CGFloat] = [7, 4]
        inner.setLineDash(dash, count: 2, phase: 0)
        primaryColor.setStroke()
        inner.stroke()
    }
}

// MARK: - 2. 迷你实时长图预览窗

private final class LongScreenshotPreviewWindow: NSPanel {
    private let previewView: LongScreenshotPreviewView

    init(frame: NSRect) {
        self.previewView = LongScreenshotPreviewView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = true
        self.sharingType = .none
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.contentView = previewView
    }

    func updatePreview(image: NSImage?, widthPx: Int, heightPx: Int) {
        previewView.update(image: image, widthPx: widthPx, heightPx: heightPx)
    }
}

private final class LongScreenshotPreviewView: NSView {
    private var previewImage: NSImage?
    private var sizeLabelText: String = ""

    func update(image: NSImage?, widthPx: Int, heightPx: Int) {
        self.previewImage = image
        self.sizeLabelText = "\(widthPx) × \(heightPx)"
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let bgPath = NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10)
        NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.15, alpha: 0.88).setFill()
        bgPath.fill()

        let stroke = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        stroke.lineWidth = 0.8
        NSColor.white.withAlphaComponent(0.22).setStroke()
        stroke.stroke()

        let headerH: CGFloat = 24
        let footerH: CGFloat = 24
        let pad: CGFloat = 6

        let title = "实时预览" as NSString
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont(name: "PingFangSC-Medium", size: 11) ?? NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.85)
        ]
        let tSz = title.size(withAttributes: titleAttrs)
        title.draw(at: NSPoint(x: (bounds.width - tSz.width) / 2, y: bounds.height - headerH + (headerH - tSz.height) / 2), withAttributes: titleAttrs)

        let imgBox = NSRect(x: pad, y: footerH, width: bounds.width - pad * 2, height: bounds.height - headerH - footerH)
        if let img = previewImage, img.size.width > 0, img.size.height > 0 {
            NSGraphicsContext.saveGraphicsState()
            let clip = NSBezierPath(roundedRect: imgBox, xRadius: 5, yRadius: 5)
            clip.addClip()

            let drawW = imgBox.width
            let drawH = img.size.height * (drawW / img.size.width)
            if drawH <= imgBox.height {
                let dst = NSRect(x: imgBox.minX, y: imgBox.maxY - drawH, width: drawW, height: drawH)
                img.draw(in: dst)
            } else {
                let dst = NSRect(x: imgBox.minX, y: imgBox.minY, width: drawW, height: drawH)
                img.draw(in: dst)
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        let sizeStr = sizeLabelText as NSString
        let sizeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.75)
        ]
        let sSz = sizeStr.size(withAttributes: sizeAttrs)
        sizeStr.draw(at: NSPoint(x: (bounds.width - sSz.width) / 2, y: (footerH - sSz.height) / 2), withAttributes: sizeAttrs)
    }
}

// MARK: - 3. 黑晶磨砂控制条窗口

private final class LongScreenshotControlWindow: NSPanel {
    private let controlView: LongScreenshotControlView

    init(
        anchorRect: NSRect,
        screenFrame: NSRect,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let barW: CGFloat = 516
        let barH: CGFloat = 44
        let gap: CGFloat = 12

        var x = anchorRect.midX - barW / 2
        x = max(screenFrame.minX + 12, min(x, screenFrame.maxX - barW - 12))

        let y: CGFloat
        if anchorRect.minY - gap - barH >= screenFrame.minY + 12 {
            y = anchorRect.minY - gap - barH
        } else if anchorRect.maxY + gap + barH <= screenFrame.maxY - 12 {
            y = anchorRect.maxY + gap
        } else {
            y = screenFrame.minY + 24
        }

        let rect = NSRect(x: x, y: y, width: barW, height: barH)
        self.controlView = LongScreenshotControlView(
            frame: NSRect(origin: .zero, size: rect.size),
            onCopy: onCopy,
            onSave: onSave,
            onPin: onPin,
            onCancel: onCancel
        )

        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.sharingType = .none
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.acceptsMouseMovedEvents = true
        self.contentView = controlView
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func updateStatus(_ status: LongScreenshotSessionManager.SessionStatus, widthPx: Int, heightPx: Int) {
        controlView.updateStatus(status, widthPx: widthPx, heightPx: heightPx)
    }
}

private final class LongScreenshotControlView: NSView {
    override var isFlipped: Bool { true }

    private enum BtnKind {
        case copy, save, pin, cancel
    }

    private struct BtnItem {
        let kind: BtnKind
        let title: String?
        let symbol: String
        let rect: NSRect
        let isPrimary: Bool
    }

    private let onCopy: () -> Void
    private let onSave: () -> Void
    private let onPin: () -> Void
    private let onCancel: () -> Void

    private var buttons: [BtnItem] = []
    private var hoveredKind: BtnKind?
    private var trackingArea: NSTrackingArea?

    private var statusText: String = "在框内向下滚动自动拼接"
    private var dotColor: NSColor = NSColor(calibratedRed: 0.22, green: 0.68, blue: 1.0, alpha: 1.0)

    init(
        frame: NSRect,
        onCopy: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.onCopy = onCopy
        self.onSave = onSave
        self.onPin = onPin
        self.onCancel = onCancel
        super.init(frame: frame)
        layoutButtons()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func layoutButtons() {
        let btnH: CGFloat = 30
        let btnY = (bounds.height - btnH) / 2
        let gap: CGFloat = 5
        let rightPad: CGFloat = 8

        let specs: [(BtnKind, String?, String, CGFloat, Bool)] = [
            (.copy, "复制", "doc.on.doc", 68, true),
            (.save, "保存", "square.and.arrow.down", 68, false),
            (.pin, "贴图", "pin.fill", 68, false),
            (.cancel, nil, "xmark", 30, false)
        ]

        let totalW = specs.reduce(CGFloat(0)) { $0 + $1.3 } + gap * CGFloat(specs.count - 1)
        var x = bounds.width - rightPad - totalW
        var list: [BtnItem] = []
        for s in specs {
            list.append(BtnItem(kind: s.0, title: s.1, symbol: s.2, rect: NSRect(x: x, y: btnY, width: s.3, height: btnH), isPrimary: s.4))
            x += s.3 + gap
        }
        buttons = list
    }

    func updateStatus(_ status: LongScreenshotSessionManager.SessionStatus, widthPx: Int, heightPx: Int) {
        switch status {
        case .waitingScroll:
            statusText = "在框内向下滚动自动拼接"
            dotColor = NSColor(calibratedRed: 0.22, green: 0.68, blue: 1.0, alpha: 1.0)
        case .stitched(let h, _):
            statusText = "已拼接 · \(widthPx) × \(h) px"
            dotColor = NSColor(calibratedRed: 0.18, green: 0.84, blue: 0.52, alpha: 1.0)
        case .scrollTooFast:
            statusText = "滚动过快，请缓慢向下滑"
            dotColor = NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.20, alpha: 1.0)
        case .reachedLimit(let h):
            statusText = "已达上限 · \(widthPx) × \(h) px"
            dotColor = NSColor(calibratedRed: 1.0, green: 0.68, blue: 0.20, alpha: 1.0)
        }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let hit = buttons.first(where: { $0.rect.contains(pt) })?.kind
        if hit != hoveredKind {
            hoveredKind = hit
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredKind != nil {
            hoveredKind = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = buttons.first(where: { $0.rect.contains(pt) }) {
            switch hit.kind {
            case .copy: onCopy()
            case .save: onSave()
            case .pin: onPin()
            case .cancel: onCancel()
            }
            return
        }
        window?.performDrag(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.15, alpha: 0.90).setFill()
        bg.fill()

        let stroke = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        stroke.lineWidth = 0.8
        NSColor.white.withAlphaComponent(0.24).setStroke()
        stroke.stroke()

        let dotRect = NSRect(x: 14, y: (bounds.height - 8) / 2, width: 8, height: 8)
        let dotGlow = NSBezierPath(ovalIn: dotRect.insetBy(dx: -2, dy: -2))
        dotColor.withAlphaComponent(0.32).setFill()
        dotGlow.fill()
        dotColor.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let textFont = NSFont(name: "PingFangSC-Medium", size: 12.5) ?? NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: textFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let nsStatus = statusText as NSString
        let sz = nsStatus.size(withAttributes: textAttrs)
        nsStatus.draw(at: NSPoint(x: 30, y: (bounds.height - sz.height) / 2 - 0.5), withAttributes: textAttrs)

        let symConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        for item in buttons {
            let isHovered = (hoveredKind == item.kind)
            let path = NSBezierPath(roundedRect: item.rect, xRadius: 8, yRadius: 8)

            if item.isPrimary {
                let fill = isHovered
                    ? NSColor(calibratedRed: 0.18, green: 0.62, blue: 1.0, alpha: 1.0)
                    : NSColor(calibratedRed: 0.11, green: 0.52, blue: 0.96, alpha: 0.95)
                fill.setFill()
                path.fill()
            } else if isHovered {
                let fill = (item.kind == .cancel)
                    ? NSColor(calibratedRed: 0.90, green: 0.28, blue: 0.26, alpha: 0.85)
                    : NSColor.white.withAlphaComponent(0.18)
                fill.setFill()
                path.fill()
            }

            let fg = NSColor.white.withAlphaComponent(item.isPrimary || isHovered ? 1.0 : 0.90)
            let sym = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(symConfig)

            if let title = item.title {
                let nsTitle = title as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: fg]
                let tSize = nsTitle.size(withAttributes: attrs)
                let iconSize: CGFloat = 13
                let iconGap: CGFloat = 4.5
                let contentW = iconSize + iconGap + tSize.width
                let startX = item.rect.minX + (item.rect.width - contentW) / 2

                if let img = sym {
                    let tinted = tint(img, color: fg)
                    let iconRect = NSRect(x: startX, y: item.rect.minY + (item.rect.height - iconSize) / 2, width: iconSize, height: iconSize)
                    tinted.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
                }
                nsTitle.draw(at: NSPoint(x: startX + iconSize + iconGap, y: item.rect.minY + (item.rect.height - tSize.height) / 2 - 0.5), withAttributes: attrs)
            } else if let img = sym {
                let tinted = tint(img, color: fg)
                let iconSize: CGFloat = 12
                let iconRect = NSRect(x: item.rect.minX + (item.rect.width - iconSize) / 2, y: item.rect.minY + (item.rect.height - iconSize) / 2, width: iconSize, height: iconSize)
                tinted.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            }
        }
    }

    private func tint(_ image: NSImage, color: NSColor) -> NSImage {
        NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}

// MARK: - 4. 轻量成功 Toast 提示

@MainActor
private final class LongScreenshotToastWindow: NSPanel {
    private static var activeToast: LongScreenshotToastWindow?

    static func show(message: String, near rect: NSRect) {
        activeToast?.orderOut(nil)
        activeToast?.close()

        let font = NSFont(name: "PingFangSC-Medium", size: 13) ?? NSFont.systemFont(ofSize: 13, weight: .medium)
        let sz = (message as NSString).size(withAttributes: [.font: font])
        let w = sz.width + 34
        let h: CGFloat = 34
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }) ?? NSScreen.main
        let vis = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = max(vis.minX + 16, min(rect.midX - w / 2, vis.maxX - w - 16))
        let y = max(vis.minY + 32, min(rect.midY - h / 2, vis.maxY - h - 32))

        let toast = LongScreenshotToastWindow(frame: NSRect(x: x, y: y, width: w, height: h), message: message, font: font)
        activeToast = toast
        toast.alphaValue = 0
        toast.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            toast.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard activeToast === toast else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                toast.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in
                    toast.orderOut(nil)
                    toast.close()
                    if activeToast === toast { activeToast = nil }
                }
            })
        }
    }

    private init(frame: NSRect, message: String, font: NSFont) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = .floating
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.contentView = ToastBadgeView(frame: NSRect(origin: .zero, size: frame.size), message: message, font: font)
    }

    private final class ToastBadgeView: NSView {
        let message: String
        let font: NSFont
        init(frame: NSRect, message: String, font: NSFont) {
            self.message = message
            self.font = font
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            NSColor(calibratedRed: 0.08, green: 0.11, blue: 0.16, alpha: 0.92).setFill()
            path.fill()
            let stroke = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            stroke.lineWidth = 0.8
            NSColor.white.withAlphaComponent(0.22).setStroke()
            stroke.stroke()

            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
            let sz = (message as NSString).size(withAttributes: attrs)
            (message as NSString).draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2), withAttributes: attrs)
        }
    }
}
