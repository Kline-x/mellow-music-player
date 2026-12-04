import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var installerChannel: FlutterMethodChannel?
  private var windowChannel: FlutterMethodChannel?
  private var floatingLyricChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    application.beginReceivingRemoteControlEvents()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    MellowAppleAudioEngine.shared.clearNowPlaying()
    MellowLxJsSandbox.shared.disposeAll()
    super.applicationWillTerminate(application)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let messenger = engineBridge.applicationRegistrar.messenger()

    // 注册 iOS 原生实时 DSP 音频与灵动岛/Now Playing 通道
    MellowAppleAudioEngine.shared.register(with: messenger)

    // 注册 iOS 原生 JavaScriptCore 零膨胀落雪沙箱通道
    MellowLxJsSandbox.shared.register(with: messenger)

    // 注册应用版本信息通道 (供 VersionCheckService 使用)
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

    // 注册 iOS 窗口与外部链接打开通道
    windowChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/window",
      binaryMessenger: messenger
    )
    windowChannel?.setMethodCallHandler { call, result in
      switch call.method {
      case "firstFrameReady", "setTheme":
        result(true)
      case "openUrl":
        guard let args = call.arguments as? [String: Any],
              let rawUrl = args["url"] as? String else {
          result(FlutterError(code: "INVALID_URL", message: "URL 不能为空", details: nil))
          return
        }
        let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), url.scheme != nil else {
          result(FlutterError(code: "INVALID_URL", message: "无效的 URL: \(rawUrl)", details: nil))
          return
        }
        DispatchQueue.main.async {
          UIApplication.shared.open(url, options: [:]) { success in
            result(success)
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    // 注册 iOS 锁屏实时歌词开关同步与桌面/Android 悬浮窗安全兜底通道
    floatingLyricChannel = FlutterMethodChannel(
      name: "com.kline.mellow_music/floating_lyric",
      binaryMessenger: messenger
    )
    floatingLyricChannel?.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      switch call.method {
      case "setLockscreenLyricEnabled":
        let enabled = (args?["enabled"] as? Bool) ?? false
        MellowAppleAudioEngine.shared.setLockscreenLyricEnabled(enabled)
        result(true)
      case "updateLyric":
        let currentLine = (args?["currentLine"] as? String) ?? (args?["lyric"] as? String) ?? ""
        let nextLine = (args?["nextLine"] as? String) ?? ""
        let lockscreenEnabled = (args?["lockscreenEnabled"] as? Bool) ?? (args?["enabled"] as? Bool)
        MellowAppleAudioEngine.shared.updateLyricLine(
          lyric: currentLine,
          nextLyric: nextLine,
          lockscreenEnabled: lockscreenEnabled
        )
        result(true)
      case "isPictureInPictureSupported":
        result(MellowAppleAudioEngine.shared.isPictureInPictureSupported)
      case "canDrawOverlays", "requestOverlayPermission", "isClickThrough", "isAlwaysOnTop":
        result(false)
      case "setVisible", "show", "hide", "setClickThrough", "setAlwaysOnTop", "setFontSize", "setPosition":
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
