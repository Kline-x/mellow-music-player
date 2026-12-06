import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'design_system/tokens.dart';
import 'design_system/theme_provider.dart';
import 'core/audio/audio_player_service.dart';
import 'core/audio/equalizer_manager.dart';
import 'core/audio/player_backend.dart';
import 'core/audio/web_audio_dsp_backend.dart';
import 'core/storage/storage_service.dart';
import 'core/services/remote_api_service.dart';
import 'core/services/version_check_service.dart';
import 'core/sources/lx_script_sandbox.dart';
import 'core/window/desktop_floating_lyric_service.dart';
import 'core/audio/windows_tray_service.dart';
import 'navigation/adaptive_scaffold.dart';

/// 全局 HTTP 覆盖器：强制所有底层连接（含 Image.network）附带桌面浏览器 User-Agent，
/// 根治各大国内音乐 CDN（网易云、酷我等）针对 Dart 默认 UA 的 403 Forbidden 屏蔽。
class MellowHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.userAgent =
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';
    return client;
  }
}

void main() async {
  if (!kIsWeb) {
    HttpOverrides.global = MellowHttpOverrides();
  }
  WidgetsFlutterBinding.ensureInitialized();

  // 非 Web 移动端启用 edgeToEdge 沉浸式系统栏适配
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS)) {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  await StorageService.instance.init();
  try {
    await LxSourceEngine.instance.initFromStorage(loadBundledAssets: false);
  } catch (e) {
    debugPrint('[Init] LxSourceEngine 配置恢复异常: $e');
  }

  // 激活 Web 端实时 10 频段 DSP 后端（非 Web 端由条件导出安全隔离并走各自原生通道）
  AudioPlayerBackendFactory.webDspBackendBuilder = () => WebAudioDspBackend();

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => ThemeProvider()),
        ChangeNotifierProvider(create: (_) => AudioPlayerService()),
        ChangeNotifierProvider<EqualizerManager>.value(
          value: EqualizerManager.instance,
        ),
      ],
      child: const MellowMusicApp(),
    ),
  );

  // 首帧渲染就绪回调：通知原生窗口淡入展现并后台激活内置落雪音源沙箱，杜绝冷启动黑屏/闪烁
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows)) {
      const MethodChannel('com.kline.mellow_music/window')
          .invokeMethod('firstFrameReady')
          .catchError((_) => null);
    }
    unawaited(
      LxSourceEngine.instance.loadBundledRealScripts().catchError((Object e) {
        debugPrint('[Init] LxSourceEngine 内置音源沙箱加载异常: $e');
      }),
    );
  });

  // 首帧立即上屏后，后台异步非阻塞并行初始化非核心重量级服务，根除启动黑屏与卡顿
  Future.microtask(() async {
    final isFlutterTest =
        !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    try {
      await VersionCheckService.instance.syncCurrentVersionFromPlatform();
    } catch (e) {
      debugPrint('[Init] VersionCheckService 版本同步异常: $e');
    }

    if (!kIsWeb) {
      // 全端（含 Android/iOS/Windows/macOS/Linux）初始化悬浮窗与锁屏歌词控制通道
      try {
        await DesktopFloatingLyricService.instance.init();
      } catch (e) {
        debugPrint('[Init] 悬浮与锁屏歌词服务初始化异常: $e');
      }

      if (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux) {
        try {
          await DesktopTrayService.instance.init();
        } catch (e) {
          debugPrint('[Init] 桌面托盘服务初始化异常: $e');
        }
      }

      if (!isFlutterTest) {
        try {
          await RemoteApiService.instance.init();
        } catch (e) {
          debugPrint('[Init] 局域网控歌 API 服务初始化异常: $e');
        }
      }
    }
  });
}

class MellowMusicApp extends StatefulWidget {
  const MellowMusicApp({super.key});

  @override
  State<MellowMusicApp> createState() => _MellowMusicAppState();
}

class _MellowMusicAppState extends State<MellowMusicApp> {
  static const List<String> _fontFamilyFallback = <String>[
    'PingFang SC',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Noto Sans CJK SC',
    'sans-serif',
  ];

  static String? _resolvePlatformFontFamily(TargetPlatform platform) {
    switch (platform) {
      case TargetPlatform.macOS:
      case TargetPlatform.iOS:
        return 'PingFang SC';
      case TargetPlatform.windows:
        return 'Microsoft YaHei UI';
      case TargetPlatform.android:
      case TargetPlatform.linux:
      case TargetPlatform.fuchsia:
        return null;
    }
  }

  late final AppLifecycleListener _lifecycleListener;

  @override
  void initState() {
    super.initState();
    _lifecycleListener = AppLifecycleListener(
      onInactive: _flushStorageNonBlocking,
      onPause: _flushStorageNonBlocking,
      onHide: _flushStorageNonBlocking,
      onDetach: _flushStorageNonBlocking,
      onExitRequested: () async {
        await _flushStorageAwaitable();
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!kIsWeb) {
      try {
        final player = context.read<AudioPlayerService>();
        RemoteApiService.instance.attachAudioPlayer(player);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _lifecycleListener.dispose();
    super.dispose();
  }

  void _flushStorageNonBlocking() {
    unawaited(_flushStorageAwaitable());
  }

  Future<void> _flushStorageAwaitable() async {
    try {
      await StorageService.instance.flushShards();
    } catch (e) {
      debugPrint('[Lifecycle] 分片刷盘异常: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final platformFontFamily = _resolvePlatformFontFamily(defaultTargetPlatform);

    return MaterialApp(
      title: 'Mellow Music · 润音',
      debugShowCheckedModeBanner: false,
      themeMode: theme.themeMode,
      themeAnimationDuration: Duration.zero,
      theme: ThemeData(
        brightness: Brightness.light,
        scaffoldBackgroundColor: MellowColors.canvasLight,
        colorScheme: ColorScheme.light(
          primary: theme.accentColor,
          surface: MellowColors.cardLight,
        ),
        appBarTheme: const AppBarTheme(
          elevation: 0,
          backgroundColor: Colors.transparent,
          systemOverlayStyle: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.dark,
            statusBarBrightness: Brightness.light,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness: Brightness.dark,
          ),
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.white.withValues(alpha: 0.72);
            }
            return Colors.white;
          }),
          trackColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return theme.accentColor;
            }
            return const Color(0xFFD6DEE9);
          }),
          trackOutlineColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return Colors.transparent;
            }
            return const Color(0xFFC5D0DF);
          }),
          trackOutlineWidth: const WidgetStatePropertyAll(1.0),
        ),
        fontFamily: platformFontFamily,
        fontFamilyFallback: _fontFamilyFallback,
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: MellowColors.canvasDark,
        colorScheme: ColorScheme.dark(
          primary: theme.accentColor,
          surface: MellowColors.cardDark,
        ),
        appBarTheme: const AppBarTheme(
          elevation: 0,
          backgroundColor: Colors.transparent,
          systemOverlayStyle: SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.light,
            statusBarBrightness: Brightness.dark,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness: Brightness.light,
          ),
        ),
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.white.withValues(alpha: 0.55);
            }
            return Colors.white;
          }),
          trackColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return theme.accentColor;
            }
            return const Color(0xFF334155);
          }),
          trackOutlineColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return Colors.transparent;
            }
            return const Color(0xFF475569);
          }),
          trackOutlineWidth: const WidgetStatePropertyAll(1.0),
        ),
        fontFamily: platformFontFamily,
        fontFamilyFallback: _fontFamilyFallback,
        useMaterial3: true,
      ),
      home: const AdaptiveScaffold(),
    );
  }
}
