import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  private static let bookmarksKey = "mellow_music_dir_bookmarks"

  private var statusItem: NSStatusItem?
  private var trayChannel: FlutterMethodChannel?
  private var windowChannel: FlutterMethodChannel?
  private var smtcChannel: FlutterMethodChannel?
  private var floatingLyricChannel: FlutterMethodChannel?
  private var installerChannel: FlutterMethodChannel?

  private var lyricToggleMenuItem: NSMenuItem?
  private var lyricLockMenuItem: NSMenuItem?
  private var topmostMenuItem: NSMenuItem?

  private weak var mainWindow: NSWindow?
  private var minimizeToTray: Bool = true
  private var isAlwaysOnTop: Bool = false
  private var isFloatingLyricVisible: Bool = false

  private lazy var floatingLyricPanel: FloatingLyricPanel = {
    let panel = FloatingLyricPanel()
    panel.onPositionChanged = { [weak self] point in
      self?.floatingLyricChannel?.invokeMethod(
        "onPositionChanged",
        arguments: ["x": Double(point.x), "y": Double(point.y)]
      )
    }
    panel.onOverlayAction = { [weak self] action in
      guard let self = self else { return }
      if action == "lock" {
        self.floatingLyricPanel.setClickThrough(true)
        self.refreshTrayMenuTitles()
      } else if action == "close" {
        self.setFloatingLyricVisible(false)
      }
      self.floatingLyricChannel?.invokeMethod(
        "onOverlayAction",
        arguments: ["action": action]
      )
    }
    return panel
  }()

  private var activeSecurityScopedURLs: [String: URL] = [:]

  private var targetWindow: NSWindow? {
    return mainWindow
      ?? NSApp.windows.first(where: { $0 is MainFlutterWindow })
      ?? NSApp.windows.first(where: { !($0 is FloatingLyricPanel) })
  }

  func registerMainWindow(_ window: NSWindow) {
    self.mainWindow = window
    window.delegate = self
    setupChannels()
    setupTray()
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    restoreSecurityScopedBookmarks()

    if let window = targetWindow {
      self.mainWindow = window
      window.delegate = self
    }

    setupTray()
    setupChannels()
    localizeAppMenu()
    showMainWindow()
  }

  override func applicationWillTerminate(_ notification: Notification) {
    MellowLxJsSandbox.shared.disposeAll()
    for url in activeSecurityScopedURLs.values {
      url.stopAccessingSecurityScopedResource()
    }
    activeSecurityScopedURLs.removeAll()
  }

  private func localizeAppMenu() {
    if let mainMenu = NSApp.mainMenu, let appMenuItem = mainMenu.items.first {
      appMenuItem.title = "润音"
      if let submenu = appMenuItem.submenu {
        submenu.title = "润音"
        for item in submenu.items {
          if item.action == #selector(NSApplication.terminate(_:)) || item.keyEquivalent == "q" {
            item.title = "退出 润音"
          } else if item.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)) {
            item.title = "关于 润音"
          } else if item.action == #selector(NSApplication.hide(_:)) {
            item.title = "隐藏 润音"
          } else if item.action == #selector(NSApplication.unhideAllApplications(_:)) {
            item.title = "显示全部"
          } else if item.action == #selector(NSApplication.hideOtherApplications(_:)) {
            item.title = "隐藏其他"
          }
        }
      }
    }
  }

  // 点击 Dock 栏图标时若窗口隐藏则重新唤醒并居前（不拦截切换应用激活态）
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMainWindow()
    return true
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    // 若开启最小化到托盘，则关闭窗口后不终止应用
    return !minimizeToTray
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return false
  }

  // 拦截 macOS 窗口关闭按钮 (红灯)，转为隐藏到托盘
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if minimizeToTray {
      sender.orderOut(nil)
      return false
    }
    return true
  }

  private func setupChannels() {
    guard let controller = targetWindow?.contentViewController as? FlutterViewController else {
      return
    }

    if trayChannel != nil { return }

    let messenger = controller.engine.binaryMessenger

    // 1. 原生实时 DSP 音频与控制中心通道
    MellowAppleAudioEngine.shared.register(with: messenger)
    MellowAppleAudioEngine.shared.onPlayingStateChanged = { [weak self] isPlaying in
      self?.floatingLyricPanel.setPlaying(isPlaying)
    }

    // 1.5 原生 JavaScriptCore 零膨胀落雪沙箱通道
    MellowLxJsSandbox.shared.register(with: messenger)

    // 2. 托盘通道
    trayChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/tray",
      binaryMessenger: messenger
    )
    trayChannel?.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      switch call.method {
      case "init":
        if let args = call.arguments as? [String: Any],
           let minToTray = args["minimizeToTray"] as? Bool {
          self.minimizeToTray = minToTray
        }
        self.setupTray()
        result(true)
      case "setMinimizeToTray":
        if let args = call.arguments as? [String: Any],
           let minToTray = args["enabled"] as? Bool {
          self.minimizeToTray = minToTray
        }
        result(true)
      case "updateTrayTooltip":
        if let args = call.arguments as? [String: Any],
           let tip = args["tooltip"] as? String {
          self.statusItem?.button?.toolTip = tip
        }
        result(true)
      case "showWindow":
        self.showMainWindow()
        result(true)
      case "hideWindow":
        self.targetWindow?.orderOut(nil)
        result(true)
      case "minimizeWindow":
        self.targetWindow?.miniaturize(nil)
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 3. 窗口控制与沙箱目录授权通道
    windowChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/window",
      binaryMessenger: messenger
    )
    windowChannel?.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      switch call.method {
      case "firstFrameReady":
        if let window = self.targetWindow {
          NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 1.0
          }
        }
        result(true)
      case "minimize":
        self.targetWindow?.miniaturize(nil)
        result(true)
      case "hide":
        self.targetWindow?.orderOut(nil)
        result(true)
      case "show":
        self.showMainWindow()
        result(true)
      case "close":
        if self.minimizeToTray {
          self.targetWindow?.orderOut(nil)
        } else {
          self.targetWindow?.close()
        }
        result(true)
      case "setTheme":
        result(true)
      case "startDrag":
        let currentEvent = NSApp.currentEvent
        let triggerDrag = { [weak self] in
          guard let window = self?.targetWindow,
                let event = currentEvent ?? NSApp.currentEvent else {
            result(false)
            return
          }
          window.performDrag(with: event)
          result(true)
        }
        if Thread.isMainThread {
          triggerDrag()
        } else {
          DispatchQueue.main.async(execute: triggerDrag)
        }
      case "openUrl":
        guard let args = call.arguments as? [String: Any],
              let rawUrl = args["url"] as? String else {
          result(FlutterError(code: "INVALID_URL", message: "URL 不能为空", details: nil))
          return
        }
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
          result(FlutterError(code: "INVALID_URL", message: "无效的 URL: \(rawUrl)", details: nil))
          return
        }
        let opened = NSWorkspace.shared.open(url)
        result(opened)
      case "openFile":
        guard let args = call.arguments as? [String: Any],
              let path = args["path"] as? String,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          result(FlutterError(code: "INVALID_PATH", message: "文件路径不能为空", details: nil))
          return
        }
        let fileURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
          result(FlutterError(code: "FILE_NOT_FOUND", message: "文件不存在: \(path)", details: nil))
          return
        }
        let opened = NSWorkspace.shared.open(fileURL)
        result(opened)
      case "pickMusicDirectory":
        self.pickMusicDirectory(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 4. 独立悬浮歌词小窗与置顶穿透通道
    floatingLyricChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/floating_lyric",
      binaryMessenger: messenger
    )
    floatingLyricChannel?.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else { return }
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "setVisible":
        let visible = (args?["visible"] as? Bool) ?? false
        self.setFloatingLyricVisible(visible)
        result(true)
      case "show":
        self.setFloatingLyricVisible(true)
        result(true)
      case "hide":
        self.setFloatingLyricVisible(false)
        result(true)
      case "setClickThrough":
        let clickThrough = (args?["clickThrough"] as? Bool) ?? false
        self.floatingLyricPanel.setClickThrough(clickThrough)
        self.refreshTrayMenuTitles()
        result(true)
      case "isClickThrough":
        result(self.floatingLyricPanel.isClickThrough)
      case "setAlwaysOnTop":
        let onTop = (args?["alwaysOnTop"] as? Bool) ?? false
        self.setMainWindowAlwaysOnTop(onTop)
        result(true)
      case "isAlwaysOnTop":
        result(self.isAlwaysOnTop)
      case "updateLyric":
        let currentLine = args?["currentLine"] as? String ?? ""
        let nextLine = args?["nextLine"] as? String ?? ""
        let title = args?["title"] as? String ?? ""
        let artist = args?["artist"] as? String ?? ""
        let lockscreenEnabled = (args?["lockscreenEnabled"] as? Bool) ?? (args?["enabled"] as? Bool)
        if let isPlaying = args?["isPlaying"] as? Bool {
          self.floatingLyricPanel.setPlaying(isPlaying)
        }
        self.floatingLyricPanel.updateLyric(
          currentLine: currentLine,
          nextLine: nextLine,
          title: title,
          artist: artist
        )
        MellowAppleAudioEngine.shared.updateLyricLine(
          lyric: currentLine,
          nextLyric: nextLine,
          lockscreenEnabled: lockscreenEnabled
        )
        result(true)
      case "setLockscreenLyricEnabled":
        let enabled = (args?["enabled"] as? Bool) ?? false
        MellowAppleAudioEngine.shared.setLockscreenLyricEnabled(enabled)
        result(true)
      case "canDrawOverlays", "requestOverlayPermission":
        result(true)
      case "setFontSize":
        let fontSize = (args?["fontSize"] as? NSNumber).map { CGFloat($0.doubleValue) }
        let level = args?["level"] as? String
        self.floatingLyricPanel.applyFontSize(fontSize, level: level)
        result(true)
      case "setPosition":
        if let x = (args?["x"] as? NSNumber)?.doubleValue,
           let y = (args?["y"] as? NSNumber)?.doubleValue {
          self.floatingLyricPanel.setPanelPosition(x: CGFloat(x), y: CGFloat(y))
        }
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 5. 应用版本检查通道 (供 VersionCheckService 统一获取版本)
    installerChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/app_installer",
      binaryMessenger: messenger
    )
    installerChannel?.setMethodCallHandler { call, result in
      switch call.method {
      case "getAppVersion":
        let info = Bundle.main.infoDictionary
        let versionName = (info?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let buildStr = (info?["CFBundleVersion"] as? String) ?? "1"
        let versionCode = Int(buildStr) ?? 1
        result([
          "versionName": versionName,
          "versionCode": versionCode
        ])
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 6. 原生多媒体控制通道绑定 (兼容 WindowsSmtcService 在 macOS 同步控制中心)
    smtcChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/smtc",
      binaryMessenger: messenger
    )
    MellowAppleAudioEngine.shared.attachFallbackSmtcChannel(smtcChannel)
    smtcChannel?.setMethodCallHandler { [weak self] (call, result) in
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "init":
        result(true)
      case "updateMetadata":
        let trackId = (args?["trackId"] as? String) ?? (args?["id"] as? String) ?? ""
        let title = args?["title"] as? String ?? ""
        let artist = args?["artist"] as? String ?? ""
        let album = args?["album"] as? String ?? ""
        let coverUrl = args?["coverUrl"] as? String ?? ""
        let durationMs = (args?["durationMs"] as? NSNumber)?.int64Value ?? 0
        let isPlaying = args?["isPlaying"] as? Bool
        MellowAppleAudioEngine.shared.updateNowPlaying(
          trackId: trackId,
          title: title,
          artist: artist,
          album: album,
          coverUrl: coverUrl,
          durationMs: durationMs,
          positionMs: -1,
          isPlaying: isPlaying
        )
        if let playing = isPlaying {
          self?.floatingLyricPanel.setPlaying(playing)
        }
        result(true)
      case "updatePlaybackState":
        let isPlaying = (args?["isPlaying"] as? Bool) ?? false
        MellowAppleAudioEngine.shared.updatePlaybackStateOnly(isPlaying: isPlaying)
        self?.floatingLyricPanel.setPlaying(isPlaying)
        result(true)
      case "updateLyricLine":
        let lyric = (args?["lyric"] as? String) ?? ""
        let nextLyric = (args?["nextLine"] as? String) ?? ""
        let lockscreenEnabled = (args?["enabled"] as? Bool) ?? (args?["lockscreenEnabled"] as? Bool)
        MellowAppleAudioEngine.shared.updateLyricLine(
          lyric: lyric,
          nextLyric: nextLyric,
          lockscreenEnabled: lockscreenEnabled
        )
        result(true)
      case "setLockscreenLyricEnabled":
        let enabled = (args?["enabled"] as? Bool) ?? false
        MellowAppleAudioEngine.shared.setLockscreenLyricEnabled(enabled)
        result(true)
      case "updateTimeline":
        let posMs = (args?["positionMs"] as? NSNumber)?.int64Value ?? 0
        let durMs = (args?["durationMs"] as? NSNumber)?.int64Value ?? 0
        MellowAppleAudioEngine.shared.updateTimelineOnly(positionMs: posMs, durationMs: durMs)
        result(true)
      case "clear":
        MellowAppleAudioEngine.shared.clearNowPlaying()
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func setupTray() {
    if statusItem == nil {
      statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    }
    guard let button = statusItem?.button else { return }

    var iconImage: NSImage? = NSImage(named: "StatusBarIcon") ?? NSImage(named: "status_bar_icon")
    if iconImage == nil {
      if #available(macOS 11.0, *) {
        iconImage = NSImage(systemSymbolName: "music.note", accessibilityDescription: "润音")
      }
    }

    if let image = iconImage {
      image.size = NSSize(width: 18, height: 18)
      image.isTemplate = true
      button.image = image
      button.imagePosition = .imageOnly
    } else {
      button.title = "♫"
    }
    button.toolTip = "润音"

    let menu = NSMenu()
    menu.addItem(NSMenuItem(title: "显示主界面", action: #selector(onShowMainWindow), keyEquivalent: "s"))
    menu.addItem(NSMenuItem.separator())
    menu.addItem(NSMenuItem(title: "播放 / 暂停", action: #selector(onTogglePlay), keyEquivalent: " "))
    menu.addItem(NSMenuItem(title: "上一首", action: #selector(onPrevTrack), keyEquivalent: "["))
    menu.addItem(NSMenuItem(title: "下一首", action: #selector(onNextTrack), keyEquivalent: "]"))
    menu.addItem(NSMenuItem.separator())

    let lyricToggle = NSMenuItem(title: "显示桌面歌词", action: #selector(onToggleFloatingLyric), keyEquivalent: "d")
    lyricToggleMenuItem = lyricToggle
    menu.addItem(lyricToggle)

    let lyricLock = NSMenuItem(title: "锁定歌词穿透", action: #selector(onToggleLyricClickThrough), keyEquivalent: "")
    lyricLockMenuItem = lyricLock
    menu.addItem(lyricLock)

    let topmostItem = NSMenuItem(title: "窗口始终置顶", action: #selector(onToggleMainWindowTopmost), keyEquivalent: "")
    topmostMenuItem = topmostItem
    menu.addItem(topmostItem)

    menu.addItem(NSMenuItem.separator())
    menu.addItem(NSMenuItem(title: "隐藏到托盘", action: #selector(onHideMainWindow), keyEquivalent: "h"))
    menu.addItem(NSMenuItem(title: "退出 润音", action: #selector(onQuitApp), keyEquivalent: "q"))

    statusItem?.menu = menu
    refreshTrayMenuTitles()
  }

  private func refreshTrayMenuTitles() {
    lyricToggleMenuItem?.title = isFloatingLyricVisible ? "隐藏桌面歌词" : "显示桌面歌词"
    lyricLockMenuItem?.title = floatingLyricPanel.isClickThrough ? "解锁桌面歌词" : "锁定歌词穿透"
    topmostMenuItem?.title = isAlwaysOnTop ? "取消窗口置顶" : "窗口始终置顶"
  }

  private func setFloatingLyricVisible(_ visible: Bool) {
    isFloatingLyricVisible = visible
    if visible {
      floatingLyricPanel.showPanel()
    } else {
      floatingLyricPanel.hidePanel()
    }
    refreshTrayMenuTitles()
  }

  private func setMainWindowAlwaysOnTop(_ onTop: Bool) {
    isAlwaysOnTop = onTop
    targetWindow?.level = onTop ? .floating : .normal
    refreshTrayMenuTitles()
  }

  private func showMainWindow() {
    guard let window = targetWindow else { return }
    window.setIsVisible(true)
    window.makeKeyAndOrderFront(nil)
    window.deminiaturize(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  // MARK: - macOS 沙箱安全音乐目录选择与 Security-Scoped Bookmark 持久化

  private func pickMusicDirectory(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      let panel = NSOpenPanel()
      panel.title = "选择本地音乐文件夹"
      panel.message = "授权“润音”扫描所选文件夹中的音频与歌词文件"
      panel.prompt = "授权扫描"
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.canCreateDirectories = false

      if let musicDir = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first {
        panel.directoryURL = musicDir
      }

      let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
        guard response == .OK, let url = panel.url else {
          result(nil)
          return
        }
        self?.registerActiveSecurityScopedURL(url)
        self?.saveSecurityScopedBookmark(for: url)
        result(url.path)
      }

      if let win = self.targetWindow, win.isVisible {
        panel.beginSheetModal(for: win, completionHandler: handleResponse)
      } else {
        NSApp.activate(ignoringOtherApps: true)
        panel.begin(completionHandler: handleResponse)
      }
    }
  }

  private func registerActiveSecurityScopedURL(_ url: URL) {
    let pathKey = url.standardizedFileURL.path
    if let existingUrl = activeSecurityScopedURLs[pathKey] {
      if existingUrl == url {
        return
      }
      existingUrl.stopAccessingSecurityScopedResource()
      activeSecurityScopedURLs.removeValue(forKey: pathKey)
    }
    if url.startAccessingSecurityScopedResource() {
      activeSecurityScopedURLs[pathKey] = url
    }
  }

  private func saveSecurityScopedBookmark(for url: URL) {
    let pathKey = url.standardizedFileURL.path
    do {
      let data = try url.bookmarkData(
        options: [.withSecurityScope],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
      var bookmarkDict = UserDefaults.standard.dictionary(forKey: Self.bookmarksKey) as? [String: Data] ?? [:]
      bookmarkDict[pathKey] = data
      // 最多保留最近 16 个目录授权，按路径键去重防止冗余堆积
      if bookmarkDict.count > 16 {
        let keysToKeep = Array(bookmarkDict.keys.filter { $0 != pathKey }.sorted().suffix(15))
        var trimmed: [String: Data] = [:]
        for key in keysToKeep {
          trimmed[key] = bookmarkDict[key]
        }
        trimmed[pathKey] = data
        bookmarkDict = trimmed
      }
      UserDefaults.standard.set(bookmarkDict, forKey: Self.bookmarksKey)
    } catch {}
  }

  private func restoreSecurityScopedBookmarks() {
    let candidates: [Data]
    if let savedDict = UserDefaults.standard.dictionary(forKey: Self.bookmarksKey) as? [String: Data] {
      candidates = Array(savedDict.values)
    } else if let legacyList = UserDefaults.standard.array(forKey: Self.bookmarksKey) as? [Data] {
      // 平滑兼容迁移旧版本数组格式书签
      candidates = legacyList
    } else {
      return
    }

    var refreshed: [String: Data] = [:]
    for data in candidates {
      var isStale = false
      do {
        let url = try URL(
          resolvingBookmarkData: data,
          options: [.withSecurityScope],
          relativeTo: nil,
          bookmarkDataIsStale: &isStale
        )
        let pathKey = url.standardizedFileURL.path
        // 若目录已被删除且无法访问，视为失效书签予以剔除
        guard FileManager.default.fileExists(atPath: pathKey) else {
          continue
        }
        registerActiveSecurityScopedURL(url)
        if isStale,
           let fresh = try? url.bookmarkData(
             options: [.withSecurityScope],
             includingResourceValuesForKeys: nil,
             relativeTo: nil
           ) {
          refreshed[pathKey] = fresh
        } else {
          refreshed[pathKey] = data
        }
      } catch {}
    }
    // 无条件回写，确保全部失效的目录书签能够被正常清理
    UserDefaults.standard.set(refreshed, forKey: Self.bookmarksKey)
  }

  // MARK: - 托盘菜单动作

  @objc private func onShowMainWindow() {
    showMainWindow()
  }

  @objc private func onHideMainWindow() {
    targetWindow?.orderOut(nil)
  }

  @objc private func onTogglePlay() {
    smtcChannel?.invokeMethod("onButtonPressed", arguments: ["button": "toggleplay"])
  }

  @objc private func onPrevTrack() {
    smtcChannel?.invokeMethod("onButtonPressed", arguments: ["button": "previous"])
  }

  @objc private func onNextTrack() {
    smtcChannel?.invokeMethod("onButtonPressed", arguments: ["button": "next"])
  }

  @objc private func onToggleFloatingLyric() {
    floatingLyricChannel?.invokeMethod("toggleFloatingLyric", arguments: nil)
  }

  @objc private func onToggleLyricClickThrough() {
    let newState = !floatingLyricPanel.isClickThrough
    floatingLyricPanel.setClickThrough(newState)
    refreshTrayMenuTitles()
    floatingLyricChannel?.invokeMethod(
      "onClickThroughChanged",
      arguments: ["clickThrough": newState]
    )
  }

  @objc private func onToggleMainWindowTopmost() {
    let newState = !isAlwaysOnTop
    setMainWindowAlwaysOnTop(newState)
    floatingLyricChannel?.invokeMethod(
      "onAlwaysOnTopChanged",
      arguments: ["alwaysOnTop": newState]
    )
  }

  @objc private func onQuitApp() {
    minimizeToTray = false
    NSApp.terminate(nil)
  }
}
