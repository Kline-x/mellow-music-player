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
    private let controlBarView = NSStackView()
    private var togglePlayButton: LyricControlButton?
    private let primaryLabel = NSTextField(labelWithString: "润音 · Mellow Music")
    private let secondaryLabel = NSTextField(labelWithString: "等待播放歌曲")

    private var currentFontSize: CGFloat = 17.5
    private var currentFontLevel: String = "normal"
    private var isClickThroughEnabled: Bool = false
    private var isPlayingState: Bool = false
    private var isHovering: Bool = false
    private var trackingArea: NSTrackingArea?
    private var isApplyingProgrammaticMove: Bool = false

    var onPositionChanged: ((CGPoint) -> Void)?
    var onOverlayAction: ((String) -> Void)?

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
        let height: CGFloat = 106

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

        // 悬停顶部微控栏 (6 个 SF Symbols 快捷按钮)
        setupControlBarView(in: root)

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

            controlBarView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            controlBarView.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            controlBarView.heightAnchor.constraint(equalToConstant: 24),

            primaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            primaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            primaryLabel.topAnchor.constraint(equalTo: controlBarView.bottomAnchor, constant: 4),

            secondaryLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            secondaryLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            secondaryLabel.topAnchor.constraint(equalTo: primaryLabel.bottomAnchor, constant: 4),
            secondaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
        ])

        refreshTrackingArea()
    }

    private func setupControlBarView(in root: NSView) {
        controlBarView.translatesAutoresizingMaskIntoConstraints = false
        controlBarView.orientation = .horizontal
        controlBarView.alignment = .centerY
        controlBarView.distribution = .gravityAreas
        controlBarView.spacing = 8.0
        controlBarView.alphaValue = 0.0
        controlBarView.isHidden = true

        let prevBtn = makeControlButton(
            action: "prev",
            symbolName: "backward.fill",
            fallbackTitle: "⏮",
            tooltip: "上一首"
        )
        let toggleBtn = makeControlButton(
            action: "togglePlay",
            symbolName: isPlayingState ? "pause.fill" : "play.fill",
            fallbackTitle: isPlayingState ? "⏸" : "▶",
            tooltip: "播放 / 暂停"
        )
        togglePlayButton = toggleBtn
        let nextBtn = makeControlButton(
            action: "next",
            symbolName: "forward.fill",
            fallbackTitle: "⏭",
            tooltip: "下一首"
        )
        let fontBtn = makeControlButton(
            action: "cycleFont",
            symbolName: "textformat.size",
            fallbackTitle: "Aa",
            tooltip: "切换字号"
        )
        let lockBtn = makeControlButton(
            action: "lock",
            symbolName: "lock.fill",
            fallbackTitle: "🔒",
            tooltip: "锁定歌词穿透"
        )
        let closeBtn = makeControlButton(
            action: "close",
            symbolName: "xmark",
            fallbackTitle: "✕",
            tooltip: "关闭桌面歌词"
        )

        [prevBtn, toggleBtn, nextBtn, fontBtn, lockBtn, closeBtn].forEach {
            controlBarView.addArrangedSubview($0)
        }
        root.addSubview(controlBarView)
    }

    private func makeControlButton(
        action: String,
        symbolName: String,
        fallbackTitle: String,
        tooltip: String
    ) -> LyricControlButton {
        let btn = LyricControlButton(actionKey: action)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.isBordered = false
        btn.setButtonType(.momentaryPushIn)
        btn.toolTip = tooltip
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 11.0
        btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        btn.target = self
        btn.action = #selector(handleControlButtonClicked(_:))
        configureControlButtonAppearance(btn, symbolName: symbolName, fallbackTitle: fallbackTitle, tooltip: tooltip)

        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 26),
            btn.heightAnchor.constraint(equalToConstant: 22),
        ])
        return btn
    }

    private func configureControlButtonAppearance(
        _ btn: LyricControlButton,
        symbolName: String,
        fallbackTitle: String,
        tooltip: String
    ) {
        if #available(macOS 11.0, *),
           let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold)
            btn.image = img.withSymbolConfiguration(config) ?? img
            btn.imagePosition = .imageOnly
            btn.contentTintColor = NSColor.white.withAlphaComponent(0.92)
            btn.title = ""
        } else {
            btn.image = nil
            btn.imagePosition = .noImage
            btn.attributedTitle = NSAttributedString(
                string: fallbackTitle,
                attributes: [
                    .foregroundColor: NSColor.white.withAlphaComponent(0.92),
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                ]
            )
        }
    }

    @objc private func handleControlButtonClicked(_ sender: LyricControlButton) {
        onOverlayAction?(sender.actionKey)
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

    func setPlaying(_ playing: Bool) {
        guard isPlayingState != playing else { return }
        isPlayingState = playing
        guard let btn = togglePlayButton else { return }
        configureControlButtonAppearance(
            btn,
            symbolName: playing ? "pause.fill" : "play.fill",
            fallbackTitle: playing ? "⏸" : "▶",
            tooltip: playing ? "暂停" : "播放"
        )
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

        let normalizedLevel = level?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedLevel == "normal" || normalizedLevel == "large" || normalizedLevel == "xlarge" {
            currentFontLevel = normalizedLevel!
        } else if currentFontSize >= 23.0 {
            currentFontLevel = "xlarge"
        } else if currentFontSize >= 19.5 {
            currentFontLevel = "large"
        } else {
            currentFontLevel = "normal"
        }

        primaryLabel.font = NSFont.systemFont(ofSize: currentFontSize, weight: .semibold)
        secondaryLabel.font = NSFont.systemFont(ofSize: max(12.0, currentFontSize * 0.72), weight: .regular)

        let desiredWidth: CGFloat
        switch currentFontLevel {
        case "xlarge":
            desiredWidth = 840.0
        case "large":
            desiredWidth = 760.0
        default:
            desiredWidth = 680.0
        }
        let desiredHeight = max(106.0, currentFontSize * 2.4 + 62.0)

        if abs(frame.width - desiredWidth) > 1.0 || abs(frame.height - desiredHeight) > 1.0 {
            var newFrame = frame
            newFrame.origin.x -= (desiredWidth - newFrame.width) / 2.0
            newFrame.origin.y -= (desiredHeight - newFrame.height) / 2.0
            newFrame.size.width = desiredWidth
            newFrame.size.height = desiredHeight
            let safeFrame = Self.clampFrameToVisibleScreen(newFrame)
            isApplyingProgrammaticMove = true
            setFrame(safeFrame, display: true)
            isApplyingProgrammaticMove = false
            refreshTrackingArea()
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
        let shouldShowControls = !isClickThroughEnabled && isHovering
        if shouldShowControls {
            controlBarView.isHidden = false
        }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            if isClickThroughEnabled {
                // 穿透锁定时隐藏毛玻璃边框背板与控制栏，呈现纯净悬浮文字防遮挡底层点击
                backgroundEffectView.animator().alphaValue = 0.0
                controlBarView.animator().alphaValue = 0.0
            } else {
                backgroundEffectView.animator().alphaValue = isHovering ? 0.92 : 0.68
                controlBarView.animator().alphaValue = shouldShowControls ? 1.0 : 0.0
            }
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            if self.isClickThroughEnabled || !self.isHovering {
                self.controlBarView.isHidden = true
            }
        })
    }
}

private final class LyricControlButton: NSButton {
    let actionKey: String

    init(actionKey: String) {
        self.actionKey = actionKey
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool {
        return false
    }
}
