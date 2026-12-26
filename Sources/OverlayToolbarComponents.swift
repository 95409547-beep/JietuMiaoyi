import Cocoa
import CoreText

/// 统一设计语言的线性矢量图标枚举（全部采用 1.38pt 等线宽、圆头圆角几何美学）
enum UnifiedToolbarIcon {
    case eye        // 原文对比
    case copy       // 复制译文
    case check      // 复制成功
    case passthrough// 鼠标穿透
    case close      // 关闭图层

    /// 在指定 13x13 图标框内用 CoreGraphics 原生矢量路径绘制，保证 Retina 下绝对锐利且风格统一
    func draw(in box: CGRect, color: NSColor, context cg: CGContext) {
        cg.saveGState()
        cg.setStrokeColor(color.cgColor)
        cg.setFillColor(color.cgColor)
        cg.setLineWidth(1.38)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)

        let cx = box.midX
        let cy = box.midY

        switch self {
        case .eye:
            let w: CGFloat = 11.4
            let h: CGFloat = 6.8
            let left = CGPoint(x: cx - w / 2, y: cy)
            let right = CGPoint(x: cx + w / 2, y: cy)
            let path = CGMutablePath()
            path.move(to: left)
            path.addQuadCurve(to: right, control: CGPoint(x: cx, y: cy - h))
            path.addQuadCurve(to: left, control: CGPoint(x: cx, y: cy + h))
            path.closeSubpath()
            cg.addPath(path)
            cg.strokePath()

            let pupilR: CGFloat = 1.65
            cg.fillEllipse(in: CGRect(x: cx - pupilR, y: cy - pupilR, width: pupilR * 2, height: pupilR * 2))

        case .copy:
            let frontRect = CGRect(x: cx - 2.6, y: cy - 5.2, width: 7.4, height: 7.4)
            let frontPath = CGPath(roundedRect: frontRect, cornerWidth: 1.8, cornerHeight: 1.8, transform: nil)
            cg.addPath(frontPath)
            cg.strokePath()

            let back = CGMutablePath()
            back.move(to: CGPoint(x: cx - 2.6, y: cy - 1.0))
            back.addLine(to: CGPoint(x: cx - 3.6, y: cy - 1.0))
            back.addArc(tangent1End: CGPoint(x: cx - 5.0, y: cy - 1.0), tangent2End: CGPoint(x: cx - 5.0, y: cy + 0.6), radius: 1.6)
            back.addLine(to: CGPoint(x: cx - 5.0, y: cy + 3.4))
            back.addArc(tangent1End: CGPoint(x: cx - 5.0, y: cy + 5.0), tangent2End: CGPoint(x: cx - 3.4, y: cy + 5.0), radius: 1.6)
            back.addLine(to: CGPoint(x: cx + 0.4, y: cy + 5.0))
            back.addArc(tangent1End: CGPoint(x: cx + 1.8, y: cy + 5.0), tangent2End: CGPoint(x: cx + 1.8, y: cy + 3.6), radius: 1.4)
            cg.addPath(back)
            cg.strokePath()

        case .check:
            let p = CGMutablePath()
            p.move(to: CGPoint(x: cx - 4.3, y: cy + 0.2))
            p.addLine(to: CGPoint(x: cx - 1.2, y: cy - 3.1))
            p.addLine(to: CGPoint(x: cx + 4.5, y: cy + 3.3))
            cg.addPath(p)
            cg.strokePath()

        case .passthrough:
            let r = CGRect(x: cx - 5.0, y: cy - 5.0, width: 10.0, height: 10.0)
            cg.saveGState()
            cg.setLineDash(phase: 0, lengths: [2.2, 2.1])
            let dashBox = CGPath(roundedRect: r, cornerWidth: 2.3, cornerHeight: 2.3, transform: nil)
            cg.addPath(dashBox)
            cg.strokePath()
            cg.restoreGState()

            let arrow = CGMutablePath()
            arrow.move(to: CGPoint(x: cx - 2.0, y: cy - 2.0))
            arrow.addLine(to: CGPoint(x: cx + 2.1, y: cy + 2.1))
            arrow.move(to: CGPoint(x: cx - 0.8, y: cy + 2.1))
            arrow.addLine(to: CGPoint(x: cx + 2.1, y: cy + 2.1))
            arrow.addLine(to: CGPoint(x: cx + 2.1, y: cy - 0.8))
            cg.addPath(arrow)
            cg.strokePath()

        case .close:
            let ring = CGRect(x: cx - 5.1, y: cy - 5.1, width: 10.2, height: 10.2)
            cg.strokeEllipse(in: ring)
            let d: CGFloat = 2.15
            let xPath = CGMutablePath()
            xPath.move(to: CGPoint(x: cx - d, y: cy - d))
            xPath.addLine(to: CGPoint(x: cx + d, y: cy + d))
            xPath.move(to: CGPoint(x: cx + d, y: cy - d))
            xPath.addLine(to: CGPoint(x: cx - d, y: cy + d))
            cg.addPath(xPath)
            cg.strokePath()
        }

        cg.restoreGState()
    }
}

/// 带立体悬浮柔光阴影与磨砂内高光描边的胶囊容器
final class GlassToolbarCapsuleView: NSView {
    override var isFlipped: Bool { true }
    let contentHolder: NSView

    override init(frame frameRect: NSRect) {
        self.contentHolder = NSView(frame: NSRect(origin: .zero, size: frameRect.size))
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.masksToBounds = false

        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        self.shadow = shadow

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frameRect.size))
        effect.material = .hudWindow
        effect.appearance = NSAppearance(named: .vibrantDark)
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = frameRect.height / 2
        effect.layer?.masksToBounds = true
        effect.layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.13, alpha: 0.72).cgColor
        effect.layer?.borderWidth = 0.8
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        addSubview(effect)

        contentHolder.frame = NSRect(origin: .zero, size: frameRect.size)
        addSubview(contentHolder)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// 跟踪鼠标悬停状态的根容器视图
final class OverlayHoverContainerView: NSView {
    override var isFlipped: Bool { true }
    var onHoverStateChanged: ((Bool) -> Void)?
    private(set) var isMouseInside: Bool = false
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        onHoverStateChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        onHoverStateChanged?(false)
    }
}

/// 精致统一的「线性矢量图标 + 像素级居中文字」胶囊按钮（标准非阻塞鼠标事件状态机）
final class ModernPillButton: NSView {
    var onClick: (() -> Void)?
    var onHoldChanged: ((Bool) -> Void)?

    private var titleText: String
    private var iconType: UnifiedToolbarIcon
    private let isHoldMode: Bool
    private let isDestructiveHover: Bool
    private var accentColor: NSColor?
    private var isActiveHighlight = false

    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(
        frame: NSRect,
        title: String,
        icon: UnifiedToolbarIcon,
        isHoldMode: Bool = false,
        isDestructiveHover: Bool = false
    ) {
        self.titleText = title
        self.iconType = icon
        self.isHoldMode = isHoldMode
        self.isDestructiveHover = isDestructiveHover
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func updateDisplay(title: String, icon: UnifiedToolbarIcon, accent: NSColor?, activeHighlight: Bool = false) {
        self.titleText = title
        self.iconType = icon
        self.accentColor = accent
        self.isActiveHighlight = activeHighlight
        needsDisplay = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil && isPressed {
            isPressed = false
            if isHoldMode {
                onHoldChanged?(false)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        needsDisplay = true
        if isHoldMode {
            onHoldChanged?(true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isHoldMode, isPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(pt)
        if inside != isHovered {
            isHovered = inside
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(pt)
        isPressed = false
        needsDisplay = true

        if isHoldMode {
            onHoldChanged?(false)
        } else if inside {
            onClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }

        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: (bounds.height - 1) / 2, yRadius: (bounds.height - 1) / 2)
        if isPressed {
            if isDestructiveHover {
                NSColor(calibratedRed: 0.96, green: 0.28, blue: 0.30, alpha: 0.85).setFill()
            } else if isHoldMode || isActiveHighlight {
                NSColor(calibratedRed: 0.14, green: 0.58, blue: 1.0, alpha: 0.88).setFill()
            } else {
                NSColor.white.withAlphaComponent(0.26).setFill()
            }
            pill.fill()
        } else if isActiveHighlight {
            NSColor(calibratedRed: 0.14, green: 0.56, blue: 0.98, alpha: isHovered ? 0.52 : 0.38).setFill()
            pill.fill()
        } else if isHovered {
            if isDestructiveHover {
                NSColor(calibratedRed: 0.98, green: 0.32, blue: 0.34, alpha: 0.32).setFill()
            } else {
                NSColor.white.withAlphaComponent(0.15).setFill()
            }
            pill.fill()
        }

        let fg: NSColor
        if let custom = accentColor {
            fg = custom
        } else if isDestructiveHover && isHovered && !isPressed {
            fg = NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.58, alpha: 1.0)
        } else if isHovered || isPressed || isActiveHighlight {
            fg = NSColor.white
        } else {
            fg = NSColor.white.withAlphaComponent(0.90)
        }

        let font = NSFont(name: "PingFangSC-Medium", size: 11.5) ?? NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let attrStr = NSAttributedString(string: titleText, attributes: [
            .font: font,
            .foregroundColor: fg
        ])
        let ctLine = CTLineCreateWithAttributedString(attrStr)

        cg.saveGState()
        cg.textMatrix = .identity
        cg.textPosition = .zero
        let inkBounds = CTLineGetImageBounds(ctLine, cg)

        let iconBoxSize: CGFloat = 13.0
        let gap: CGFloat = 4.2
        let totalContentWidth = iconBoxSize + gap + inkBounds.width
        let startX = (bounds.width - totalContentWidth) / 2.0

        let iconRect = CGRect(
            x: startX,
            y: (bounds.height - iconBoxSize) / 2.0,
            width: iconBoxSize,
            height: iconBoxSize
        )
        iconType.draw(in: iconRect, color: fg, context: cg)

        let textDrawX = startX + iconBoxSize + gap - inkBounds.minX
        let textDrawY = bounds.midY - inkBounds.midY
        cg.textPosition = CGPoint(x: textDrawX, y: textDrawY)
        CTLineDraw(ctLine, cg)
        cg.restoreGState()
    }
}
