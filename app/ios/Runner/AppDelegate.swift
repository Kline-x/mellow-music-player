import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var installerChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    application.beginReceivingRemoteControlEvents()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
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
  }
}
