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

  bool _isEnabled = false;
  bool _isLocked = false;
  bool _isAlwaysOnTop = false;
  String _fontSizeLevel = 'normal'; // 'normal', 'large', 'xlarge'
  Offset? _position;

  // 最近推送的歌词快照：用于幂等去重与重新打开原生窗口时立即补推
  String? _lastTrackId;
  String? _lastCurrentLine;
  String? _lastNextLine;
  Track? _lastTrack;

  bool get isInitialized => _isInitialized;
  bool get isEnabled => _isEnabled;
  bool get isLocked => _isLocked;
  bool get isAlwaysOnTop => _isAlwaysOnTop;
  String get fontSizeLevel => _fontSizeLevel;
  Offset? get position => _position;

  bool get isWindows => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  bool get isMacOS => !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
  bool get isLinux => !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  /// Windows 与 macOS 使用真·独立顶层透明原生歌词窗口，不占用主窗口 Stack
  bool get hasNativeFloatingWindow => isWindows || isMacOS;

  /// 仅 Windows 与 macOS 原生支持系统级置顶与独立小窗鼠标穿透
  bool get supportsWindowPinning => isWindows || isMacOS;
  bool get supportsClickThrough => isWindows || isMacOS;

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
  }

  /// 初始化服务并恢复本地持久化配置
  Future<void> init() async {
    final storage = StorageService.instance;
    _isEnabled = storage.getFloatingLyricEnabled() ?? false;
    _isLocked = storage.getFloatingLyricLocked() ?? false;
    _isAlwaysOnTop = storage.getFloatingLyricAlwaysOnTop() ?? false;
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

    // 同步初始配置至双端原生悬浮歌词窗口 (macOS NSPanel / Windows HWND)
    if (hasNativeFloatingWindow) {
      await _invokeNativeFontSize(_fontSizeLevel);
      if (_position != null) {
        await _invokeNativePosition(_position!);
      }
      if (_isAlwaysOnTop) {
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

  /// 开启 / 关闭桌面悬浮歌词
  Future<void> setEnabled(bool value) async {
    if (_isEnabled == value) return;
    _isEnabled = value;
    await StorageService.instance.saveFloatingLyricEnabled(value);

    if (hasNativeFloatingWindow) {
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

    notifyListeners();
  }

  Future<void> show() => setEnabled(true);
  Future<void> hide() => setEnabled(false);

  Future<void> toggleEnabled() async {
    await setEnabled(!_isEnabled);
  }

  /// 切换锁定状态 (在 Windows/macOS 上独立作用于歌词小窗开启鼠标点击穿透)
  Future<void> setLocked(bool value) async {
    if (_isLocked == value) return;
    _isLocked = value;
    await StorageService.instance.saveFloatingLyricLocked(value);

    if (hasNativeFloatingWindow && _isEnabled) {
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
    if (hasNativeFloatingWindow) {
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
    if (hasNativeFloatingWindow) {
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

    if (!hasNativeFloatingWindow || !_isEnabled) return;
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

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}
