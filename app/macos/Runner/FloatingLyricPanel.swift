import Cocoa

/// macOS 原生独立透明置顶桌面悬浮歌词窗口 (NSPanel)
///
/// 特性：
/// 1. 独立于主窗口之外的 .borderless + .nonactivatingPanel 浮动面板，主窗口最小化或隐藏至托盘后持续显示；
/// 2. level = .statusBar + collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]，跨桌面空间与全屏应用置顶可见；
/// 3. 仅针对自身面板切换 ignoresMouseEvents 实现独立鼠标穿透锁定，绝对不会影响主窗口响应；
/// 4. 支持鼠标拖拽定位与三档字号自适应排版，记忆位置到本地偏好。
final class FloatingLyricPanel: NSPanel {

    private static let posXKey = "mellow_floating_lyric_pos_x"
    private static let posYKey = "mellow_floating_lyric_pos_y"
    private static let minVisibleIntersectionWidth: CGFloat = 80.0
    private static let minVisibleIntersectionHeight: CGFloat = 40.0

    private let backgroundEffectView = NSVisualEffectView()
    private let borderOverlayView = NSView()
    private let primaryLabel = NSTextField(labelWithString: "润音 · Mellow Music")
    private let secondaryLabel = NSTextField(labelWithString: "等待播放歌曲")

    private var currentFontSize: CGFloat = 17.5
    private var isClickThroughEnabled: Bool = false
    private var isHovering: Bool = false
    private var trackingArea: NSTrackingArea?
    private var isApplyingProgrammaticMove: Bool = false

    var onPositionChanged: ((CGPoint) -> Void)?

    init() {
        let initialRect = FloatingLyricPanel.loadInitialFrame()
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configurePanelBehavior()
        setupContentViews()
        applyFontSize(17.5, level: "normal")

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowDidMove(_:)),
            name: NSWindow.didMoveNotification,
            object: self
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private static func hasSufficientVisibleIntersection(_ rect: NSRect) -> Bool {
        let requiredWidth = min(minVisibleIntersectionWidth, rect.width)
        let requiredHeight = min(minVisibleIntersectionHeight, rect.height)
        return NSScreen.screens.contains { screen in
            let intersection = screen.visibleFrame.intersection(rect)
            return !intersection.isNull
                && intersection.width >= requiredWidth
                && intersection.height >= requiredHeight
        }
    }

    private static func clampFrameToVisibleScreen(_ candidate: NSRect) -> NSRect {
        if hasSufficientVisibleIntersection(candidate) {
            return candidate
        }
        let targetVisible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minX = targetVisible.minX
        let maxX = max(targetVisible.minX, targetVisible.maxX - candidate.width)
        let clampedX = min(max(candidate.origin.x, minX), maxX)

        let minY = targetVisible.minY
        let maxY = max(targetVisible.minY, targetVisible.maxY - candidate.height)
        let clampedY = min(max(candidate.origin.y, minY), maxY)
        return NSRect(x: clampedX, y: clampedY, width: candidate.width, height: candidate.height)
    }

    private static func loadInitialFrame() -> NSRect {
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 680
        let height: CGFloat = 92

        let defaults = UserDefaults.standard
        if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
            let x = CGFloat(defaults.double(forKey: posXKey))
            let y = CGFloat(defaults.double(forKey: posYKey))
            let saved = NSRect(x: x, y: y, width: width, height: height)
            // 确保记忆坐标与当前屏幕至少保留 80x40pt 可见交集，否则拉回主屏可见区
            if hasSufficientVisibleIntersection(saved) {
                return saved
            }
            return clampFrameToVisibleScreen(saved)
        }

        let defaultX = screen.origin.x + (screen.width - width) / 2.0
        let defaultY = screen.origin.y + 72.0
        return NSRect(x: defaultX, y: defaultY, width: width, height: height)
    }

    private func configurePanelBehavior() {
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        worksWhenModal = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
    }

    private func setupContentViews() {
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = root

        // 毛玻璃透明渐变背板
        backgroundEffectView.translatesAutoresizingMaskIntoConstraints = false
        backgroundEffectView.blendingMode = .behindWindow
        backgroundEffectView.material = .hudWindow
        backgroundEffectView.state = .active
        backgroundEffectView.wantsLayer = true
        backgroundEffectView.layer?.cornerRadius = 18.0
        backgroundEffectView.layer?.masksToBounds = true
        backgroundEffectView.alphaValue = 0.72
        root.addSubview(backgroundEffectView)

        borderOverlayView.translatesAutoresizingMaskIntoConstraints = false
        borderOverlayView.wantsLayer = true
        borderOverlayView.layer?.cornerRadius = 18.0
        borderOverlayView.layer?.borderWidth = 1.0
        borderOverlayView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        borderOverlayView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        backgroundEffectView.addSubview(borderOverlayView)

        // 柔和发光双行歌词标签
        let textShadow = NSShadow()
        textShadow.shadowColor = NSColor.black.withAlphaComponent(0.85)
        textShadow.shadowBlurRadius = 6.0
        textShadow.shadowOffset = NSSize(width: 0, height: -1)

        primaryLabel.translatesAutoresizingMaskIntoConstraints = false
        primaryLabel.alignment = .center
        primaryLabel.lineBreakMode = .byTruncatingTail
        primaryLabel.maximumNumberOfLines = 1
        primaryLabel.textColor = NSColor(srgbRed: 0.98, green: 0.99, blue: 1.0, alpha: 1.0)
        primaryLabel.wantsLayer = true
        primaryLabel.shadow = textShadow
        root.addSubview(primaryLabel)

        secondaryLabel.translatesAutoresizingMaskIntoConstraints = false
        secondaryLabel.alignment = .center
        secondaryLabel.lineBreakMode = .byTruncatingTail
        secondaryLabel.maximumNumberOfLines = 1
        secondaryLabel.textColor = NSColor.white.withAlphaComponent(0.74)
        secondaryLabel.wantsLayer = true
        secondaryLabel.shadow = textShadow
        root.addSubview(secondaryLabel)

        NSLayoutConstraint.activate([
            backgroundEffectView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            backgroundEffectView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            backgroundEffectView.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            backgroundEffectView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),

            borderOverlayView.leadingAnchor.constraint(equalTo: backgroundEffectView.leadingAnchor),
            borderOverlayView.trailingAnchor.constraint(equalTo: backgroundEffectView.trailingAnchor),
            borderOverlayView.topAnchor.constraint(equalTo: backgroundEffectView.topAnchor),
            borderOverlayView.bottomAnchor.constraint(equalTo: backgroundEffectView.bottomAnchor),

            primaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            primaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            primaryLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),

            secondaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            secondaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            secondaryLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: 4),
            secondaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
        ])

        refreshTrackingArea()
    }

    private func refreshTrackingArea() {
        guard let root = contentView else { return }
        if let old = trackingArea {
            root.removeTrackingArea(old)
        }
        let area = NSTrackingArea(
            rect: root.bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        root.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateBackdropVisibility()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateBackdropVisibility()
    }

    @objc private func handleWindowDidMove(_ notification: Notification) {
        guard !isApplyingProgrammaticMove else { return }
        persistCurrentPosition()
    }

    @objc private func handleScreenParametersChanged(_ notification: Notification) {
        let safeFrame = Self.clampFrameToVisibleScreen(frame)
        if safeFrame.origin != frame.origin {
            isApplyingProgrammaticMove = true
            setFrameOrigin(safeFrame.origin)
            isApplyingProgrammaticMove = false
            persistCurrentPosition()
        }
    }

    // MARK: - 对外控制 API

    func showPanel() {
        orderFrontRegardless()
        updateBackdropVisibility()
    }

    func hidePanel() {
        orderOut(nil)
    }

    func setClickThrough(_ enabled: Bool) {
        isClickThroughEnabled = enabled
        // 仅作用于当前歌词面板，绝不修改主窗口的 ignoresMouseEvents
        ignoresMouseEvents = enabled
        isMovableByWindowBackground = !enabled
        if enabled {
            isHovering = false
        }
        updateBackdropVisibility()
    }

    var isClickThrough: Bool {
        return isClickThroughEnabled
    }

    func updateLyric(currentLine: String, nextLine: String, title: String, artist: String) {
        let primary = currentLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondary = nextLine.trimmingCharacters(in: .whitespacesAndNewlines)

        if !primary.isEmpty {
            primaryLabel.stringValue = primary
        } else if !title.isEmpty {
            primaryLabel.stringValue = artist.isEmpty ? title : "\(title) · \(artist)"
        } else {
            primaryLabel.stringValue = "润音 · Mellow Music"
        }

        if !secondary.isEmpty {
            secondaryLabel.stringValue = secondary
        } else if !title.isEmpty && !primary.isEmpty {
            secondaryLabel.stringValue = artist.isEmpty ? title : "\(title) - \(artist)"
        } else {
            secondaryLabel.stringValue = ""
        }
    }

    func applyFontSize(_ fontSize: CGFloat?, level: String?) {
        let target: CGFloat
        if let fs = fontSize, fs > 10.0 {
            target = fs
        } else {
            switch level?.lowercased() {
            case "xlarge":
                target = 24.0
            case "large":
                target = 20.5
            default:
                target = 17.5
            }
        }
        currentFontSize = max(13.0, min(32.0, target))
        primaryLabel.font = NSFont.systemFont(ofSize: currentFontSize, weight: .semibold)
        secondaryLabel.font = NSFont.systemFont(ofSize: max(12.0, currentFontSize * 0.72), weight: .regular)

        let desiredHeight = max(84.0, currentFontSize * 2.4 + 46.0)
        if abs(frame.height - desiredHeight) > 1.0 {
            var newFrame = frame
            let delta = desiredHeight - newFrame.height
            newFrame.origin.y -= delta / 2.0
            newFrame.size.height = desiredHeight
            setFrame(newFrame, display: true)
        }
    }

    func setPanelPosition(x: CGFloat, y: CGFloat) {
        let candidate = NSRect(x: x, y: y, width: frame.width, height: frame.height)
        let safeFrame = Self.clampFrameToVisibleScreen(candidate)
        isApplyingProgrammaticMove = true
        setFrameOrigin(safeFrame.origin)
        isApplyingProgrammaticMove = false
        persistCurrentPosition()
    }

    private func persistCurrentPosition() {
        let defaults = UserDefaults.standard
        defaults.set(Double(frame.origin.x), forKey: Self.posXKey)
        defaults.set(Double(frame.origin.y), forKey: Self.posYKey)
        onPositionChanged?(frame.origin)
    }

    private func updateBackdropVisibility() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            if isClickThroughEnabled {
                // 穿透锁定时隐藏毛玻璃边框背板，呈现纯净悬浮文字防遮挡底层点击
                backgroundEffectView.animator().alphaValue = 0.0
            } else {
                backgroundEffectView.animator().alphaValue = isHovering ? 0.92 : 0.68
            }
        }
    }
}
