import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../storage/storage_service.dart';
import '../audio/track_model.dart';

/// 桌面悬浮歌词与系统级独立窗口置顶/穿透管理服务
class DesktopFloatingLyricService extends ChangeNotifier {
  static const String channelName = 'com.kline.mellow_music/floating_lyric';
  static final DesktopFloatingLyricService instance =
      DesktopFloatingLyricService._internal();

  DesktopFloatingLyricService._internal();

  MethodChannel _channel = const MethodChannel(channelName);
  bool _isInitialized = false;
  bool _nativeChannelUnavailable = false;

  bool _isEnabled = false;
  bool _isLocked = false;
  bool _isAlwaysOnTop = false;
  bool _lockscreenLyricEnabled = true;
  String _fontSizeLevel = 'normal'; // 'normal', 'large', 'xlarge'
  Offset? _position;

  Object? _playbackControllerOwner;
  VoidCallback? _onPrevAction;
  VoidCallback? _onTogglePlayAction;
  VoidCallback? _onNextAction;
  void Function(bool enabled)? _onLockscreenLyricChanged;

  // 最近推送的歌词快照：用于幂等去重与重新打开原生窗口时立即补推
  String? _lastTrackId;
  String? _lastCurrentLine;
  String? _lastNextLine;
  Track? _lastTrack;

  bool get isInitialized => _isInitialized;
  bool get isEnabled => _isEnabled;
  bool get isLocked => _isLocked;
  bool get isAlwaysOnTop => _isAlwaysOnTop;
  bool get lockscreenLyricEnabled => _lockscreenLyricEnabled;
  String get fontSizeLevel => _fontSizeLevel;
  Offset? get position => _position;

  bool get isWindows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  bool get isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  bool get isLinux => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;
  bool get isAndroid => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  bool get isIOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  /// Windows 与 macOS 使用真·独立顶层透明原生歌词窗口，不占用主窗口 Stack
  bool get hasNativeFloatingWindow => isWindows || isMacOS;

  /// Windows / macOS 独立原生小窗与 Android SYSTEM_ALERT_WINDOW 系统悬浮窗支持能力标识
  bool get supportsSystemOverlay => isWindows || isMacOS || isAndroid;

  /// 仅 Windows 与 macOS 原生支持主窗口系统级置顶；独立悬浮窗支持点击穿透
  bool get supportsWindowPinning => isWindows || isMacOS;
  bool get supportsClickThrough => isWindows || isMacOS || isAndroid;

  /// 根据字号档位映射标准字号像素值
  static double fontSizeForLevel(String level) {
    switch (level) {
      case 'large':
        return 20.5;
      case 'xlarge':
        return 24.0;
      case 'normal':
      default:
        return 17.5;
    }
  }

  double get fontSize => fontSizeForLevel(_fontSizeLevel);

  static String _normalizeFontSizeLevel(String? level) {
    if (level == 'large' || level == 'xlarge' || level == 'normal') {
      return level!;
    }
    return 'normal';
  }

  @visibleForTesting
  void setMockMethodChannel(MethodChannel channel) {
    _channel = channel;
    _nativeChannelUnavailable = false;
  }

  /// 绑定当前活跃播放服务回调，响应系统级悬浮窗微控操作与锁屏歌词开关切换
  void attachPlaybackController({
    required Object owner,
    required VoidCallback onPrevious,
    required VoidCallback onTogglePlay,
    required VoidCallback onNext,
    void Function(bool enabled)? onLockscreenLyricEnabledChanged,
  }) {
    _playbackControllerOwner = owner;
    _onPrevAction = onPrevious;
    _onTogglePlayAction = onTogglePlay;
    _onNextAction = onNext;
    _onLockscreenLyricChanged = onLockscreenLyricEnabledChanged;
  }

  /// 解绑播控回调（仅当 owner 匹配时安全清理，避免误清后继实例）
  void detachPlaybackController(Object owner) {
    if (!identical(_playbackControllerOwner, owner)) return;
    _playbackControllerOwner = null;
    _onPrevAction = null;
    _onTogglePlayAction = null;
    _onNextAction = null;
    _onLockscreenLyricChanged = null;
  }

  /// 初始化服务并恢复本地持久化配置
  Future<void> init() async {
    final storage = StorageService.instance;
    _isEnabled = storage.getFloatingLyricEnabled() ?? false;
    _isLocked = storage.getFloatingLyricLocked() ?? false;
    _isAlwaysOnTop = storage.getFloatingLyricAlwaysOnTop() ?? false;
    _lockscreenLyricEnabled = storage.getLockscreenLyricEnabled();
    _fontSizeLevel =
        _normalizeFontSizeLevel(storage.getFloatingLyricFontSize());

    final posX = storage.getFloatingLyricPosX();
    final posY = storage.getFloatingLyricPosY();
    if (posX != null && posY != null) {
      _position = Offset(posX, posY);
    } else {
      _position = null;
    }

    _channel.setMethodCallHandler(_handleNativeCall);
    _isInitialized = true;
    _nativeChannelUnavailable = false;

    // 同步初始配置至跨端原生悬浮歌词/锁屏歌词通道
    if (supportsSystemOverlay || isIOS) {
      await _invokeNativeLockscreenLyricEnabled(_lockscreenLyricEnabled);
    }

    if (supportsSystemOverlay && !_nativeChannelUnavailable) {
      if (isAndroid && _isEnabled) {
        final granted = await canDrawOverlays();
        if (!granted) {
          _isEnabled = false;
        }
      }
      await _invokeNativeFontSize(_fontSizeLevel);
      if (_position != null) {
        await _invokeNativePosition(_position!);
      }
      if (hasNativeFloatingWindow && _isAlwaysOnTop) {
        await _invokeNativeAlwaysOnTop(_isAlwaysOnTop);
      }
      await _invokeNativeSetVisible(_isEnabled);
      if (_isLocked && _isEnabled) {
        await _invokeNativeClickThrough(true);
      }
    }

    notifyListeners();
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'toggleFloatingLyric':
        await toggleEnabled();
        break;
      case 'onOverlayAction':
        final rawAction = call.arguments is Map
            ? ((call.arguments as Map)['action'] ??
                    (call.arguments as Map)['type'] ??
                    '')
                .toString()
            : (call.arguments?.toString() ?? '');
        switch (rawAction.trim()) {
          case 'prev':
          case 'previous':
            _onPrevAction?.call();
            break;
          case 'togglePlay':
          case 'toggle_play':
          case 'playPause':
          case 'play_pause':
            _onTogglePlayAction?.call();
            break;
          case 'next':
            _onNextAction?.call();
            break;
          case 'cycleFont':
          case 'cycle_font':
            await cycleFontSize();
            break;
          case 'lock':
          case 'toggleLock':
            await toggleLocked();
            break;
          case 'close':
            await setEnabled(false);
            break;
          default:
            break;
        }
        return true;
      case 'onAlwaysOnTopChanged':
        if (call.arguments is Map) {
          final args = call.arguments as Map;
          final onTop = args['alwaysOnTop'] as bool? ?? false;
          _isAlwaysOnTop = onTop;
          await StorageService.instance.saveFloatingLyricAlwaysOnTop(onTop);
          notifyListeners();
        }
        break;
      case 'onClickThroughChanged':
        if (call.arguments is Map) {
          final args = call.arguments as Map;
          final clickThrough = args['clickThrough'] as bool? ?? false;
          _isLocked = clickThrough;
          await StorageService.instance.saveFloatingLyricLocked(clickThrough);
          notifyListeners();
        }
        break;
      case 'onPositionChanged':
        if (call.arguments is Map) {
          final args = call.arguments as Map;
          final x = (args['x'] as num?)?.toDouble();
          final y = (args['y'] as num?)?.toDouble();
          if (x != null && y != null) {
            _position = Offset(x, y);
            await StorageService.instance.saveFloatingLyricPosition(x, y);
            notifyListeners();
          }
        }
        break;
      default:
        break;
    }
  }

  /// 查询当前系统悬浮窗覆盖层权限（仅 Android 需显式权限探测）
  Future<bool> canDrawOverlays() async {
    if (!isAndroid) return true;
    if (_nativeChannelUnavailable) return true;
    try {
      final allowed = await _channel.invokeMethod<bool>('canDrawOverlays');
      return allowed ?? true;
    } on MissingPluginException {
      _nativeChannelUnavailable = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 请求 Android 系统悬浮窗覆盖权限
  Future<bool> requestOverlayPermission() async {
    if (!isAndroid) return true;
    if (_nativeChannelUnavailable) return false;
    try {
      final requested =
          await _channel.invokeMethod<bool>('requestOverlayPermission');
      return requested ?? false;
    } on MissingPluginException {
      _nativeChannelUnavailable = true;
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 开启 / 关闭系统级悬浮歌词（Android 开启前自动校验悬浮窗权限）
  Future<void> setEnabled(bool value) async {
    if (_isEnabled == value) return;

    if (value && isAndroid && !_nativeChannelUnavailable) {
      final allowed = await canDrawOverlays();
      if (!allowed) {
        await requestOverlayPermission();
        return;
      }
    }

    _isEnabled = value;
    await StorageService.instance.saveFloatingLyricEnabled(value);
    notifyListeners();

    if (supportsSystemOverlay && !_nativeChannelUnavailable) {
      await _invokeNativeSetVisible(value);
      if (value) {
        await _invokeNativeFontSize(_fontSizeLevel);
        if (_position != null) {
          await _invokeNativePosition(_position!);
        }
        await _invokeNativeClickThrough(_isLocked);
        if (_lastCurrentLine != null) {
          await _invokeNativeUpdateLyric(
            currentLine: _lastCurrentLine!,
            nextLine: _lastNextLine ?? '',
            track: _lastTrack,
          );
        }
      } else if (_isLocked) {
        await _invokeNativeClickThrough(false);
      }
    }
  }

  /// 开启 / 关闭锁屏与蓝牙车载实时歌词并持久化
  Future<void> setLockscreenLyricEnabled(bool value) async {
    if (_lockscreenLyricEnabled == value) return;
    _lockscreenLyricEnabled = value;
    await StorageService.instance.saveLockscreenLyricEnabled(value);
    if (supportsSystemOverlay || isIOS) {
      await _invokeNativeLockscreenLyricEnabled(value);
    }
    _onLockscreenLyricChanged?.call(value);
    notifyListeners();
  }

  Future<void> show() => setEnabled(true);
  Future<void> hide() => setEnabled(false);

  Future<void> toggleEnabled() async {
    await setEnabled(!_isEnabled);
  }

  /// 切换锁定状态 (在 Windows/macOS/Android 上独立作用于歌词小窗开启鼠标/触摸点击穿透)
  Future<void> setLocked(bool value) async {
    if (_isLocked == value) return;
    _isLocked = value;
    await StorageService.instance.saveFloatingLyricLocked(value);

    if (supportsSystemOverlay && _isEnabled) {
      await _invokeNativeClickThrough(value);
    }

    notifyListeners();
  }

  Future<void> setClickThrough(bool value) => setLocked(value);

  Future<void> toggleLocked() async {
    await setLocked(!_isLocked);
  }

  /// 切换主窗口系统级置顶 (Win32 HWND_TOPMOST / macOS floating)
  Future<void> setAlwaysOnTop(bool value) async {
    if (_isAlwaysOnTop == value) return;
    _isAlwaysOnTop = value;
    await StorageService.instance.saveFloatingLyricAlwaysOnTop(value);

    if (hasNativeFloatingWindow) {
      await _invokeNativeAlwaysOnTop(value);
    }

    notifyListeners();
  }

  Future<void> toggleAlwaysOnTop() async {
    await setAlwaysOnTop(!_isAlwaysOnTop);
  }

  /// 切换字号档位并同步原生小窗字号
  Future<void> setFontSizeLevel(String level) async {
    final normalized = _normalizeFontSizeLevel(level);
    _fontSizeLevel = normalized;
    await StorageService.instance.saveFloatingLyricFontSize(normalized);
    if (supportsSystemOverlay) {
      await _invokeNativeFontSize(normalized);
    }
    notifyListeners();
  }

  Future<void> cycleFontSize() async {
    switch (_fontSizeLevel) {
      case 'normal':
        await setFontSizeLevel('large');
        break;
      case 'large':
        await setFontSizeLevel('xlarge');
        break;
      case 'xlarge':
      default:
        await setFontSizeLevel('normal');
        break;
    }
  }

  /// 保存桌面歌词拖拽定位坐标并同步原生小窗位置
  Future<void> savePosition(Offset pos) async {
    _position = pos;
    await StorageService.instance.saveFloatingLyricPosition(pos.dx, pos.dy);
    if (supportsSystemOverlay) {
      await _invokeNativePosition(pos);
    }
    notifyListeners();
  }

  /// 仅当歌词行内容变化时推送至原生独立歌词窗口 (内置幂等去重)
  Future<void> updateLyric({
    required String currentLine,
    required String nextLine,
    Track? track,
  }) async {
    final trackId = track?.id;
    if (_lastCurrentLine == currentLine &&
        _lastNextLine == nextLine &&
        _lastTrackId == trackId) {
      return;
    }

    _lastTrackId = trackId;
    _lastCurrentLine = currentLine;
    _lastNextLine = nextLine;
    _lastTrack = track;

    if (!supportsSystemOverlay || !_isEnabled) return;
    await _invokeNativeUpdateLyric(
      currentLine: currentLine,
      nextLine: nextLine,
      track: track,
    );
  }

  Future<void> _invokeNativeUpdateLyric({
    required String currentLine,
    required String nextLine,
    Track? track,
  }) async {
    try {
      await _channel.invokeMethod('updateLyric', {
        'currentLine': currentLine,
        'nextLine': nextLine,
        'title': track?.title ?? '',
        'artist': track?.artist ?? '',
      });
    } catch (_) {}
  }

  Future<void> _invokeNativeSetVisible(bool visible) async {
    try {
      await _channel.invokeMethod('setVisible', {'visible': visible});
    } catch (_) {
      try {
        await _channel.invokeMethod(visible ? 'show' : 'hide');
      } catch (_) {}
    }
  }

  Future<void> _invokeNativeFontSize(String level) async {
    try {
      await _channel.invokeMethod('setFontSize', {
        'fontSize': fontSizeForLevel(level),
        'level': level,
      });
    } catch (_) {}
  }

  Future<void> _invokeNativePosition(Offset pos) async {
    try {
      await _channel.invokeMethod('setPosition', {
        'x': pos.dx,
        'y': pos.dy,
      });
    } catch (_) {}
  }

  Future<void> _invokeNativeAlwaysOnTop(bool onTop) async {
    try {
      await _channel.invokeMethod('setAlwaysOnTop', {'alwaysOnTop': onTop});
    } catch (_) {}
  }

  Future<void> _invokeNativeClickThrough(bool clickThrough) async {
    try {
      await _channel
          .invokeMethod('setClickThrough', {'clickThrough': clickThrough});
    } catch (_) {}
  }

  Future<void> _invokeNativeLockscreenLyricEnabled(bool enabled) async {
    try {
      await _channel
          .invokeMethod('setLockscreenLyricEnabled', {'enabled': enabled});
    } on MissingPluginException {
      _nativeChannelUnavailable = true;
    } catch (_) {}
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}
