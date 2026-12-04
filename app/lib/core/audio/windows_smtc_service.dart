import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'track_model.dart';

/// SMTC 按钮事件枚举
enum SmtcButtonAction {
  play,
  pause,
  togglePlay,
  next,
  previous,
  stop,
}

/// 桌面端系统级媒体控制 (Windows SMTC & macOS Now Playing) 服务
/// 负责与 Windows 10/11 SystemMediaTransportControls 及 macOS 控制中心/媒体键通信
class WindowsSmtcService {
  static const String channelName = 'com.kline.mellow_music/smtc';
  static final WindowsSmtcService instance = WindowsSmtcService._internal();

  WindowsSmtcService._internal();

  MethodChannel _channel = const MethodChannel(channelName);
  bool _initialized = false;
  bool _isSupportedPlatform = false;
  bool _hasMockChannel = false;

  void Function(SmtcButtonAction action)? _onActionCallback;
  void Function(Duration position)? _onSeekCallback;

  // 上报状态快照 (用于测试断言与状态恢复)
  Track? _lastTrack;
  bool? _lastIsPlaying;
  Duration? _lastPosition;
  Duration? _lastDuration;
  String? _lastLyricLine;
  bool? _lastLockscreenLyricEnabled;

  Track? get lastTrack => _lastTrack;
  bool? get lastIsPlaying => _lastIsPlaying;
  Duration? get lastPosition => _lastPosition;
  Duration? get lastDuration => _lastDuration;
  String? get lastLyricLine => _lastLyricLine;
  bool get isInitialized => _initialized;

  /// 当前是否运行在支持系统级媒体控制中心的桌面端 (Windows / macOS)
  bool get isSupportedDesktopPlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// 测试专用的 MethodChannel 注入器
  @visibleForTesting
  void setMockMethodChannel(MethodChannel channel) {
    _channel = channel;
    _hasMockChannel = true;
    _isSupportedPlatform = true;
  }

  /// 初始化桌面系统媒体控制监听
  Future<void> init({
    required void Function(SmtcButtonAction action) onAction,
    void Function(Duration position)? onSeek,
  }) async {
    _onActionCallback = onAction;
    _onSeekCallback = onSeek;

    // 同时放开支持 Windows 与 macOS 原生媒体控制中心
    _isSupportedPlatform = _hasMockChannel || isSupportedDesktopPlatform;

    _channel.setMethodCallHandler(_handleNativeMethodCall);

    if (_isSupportedPlatform) {
      try {
        await _channel.invokeMethod('init');
        _initialized = true;
      } catch (e) {
        debugPrint('[WindowsSmtcService] 系统媒体控制原生通道初始化降级: $e');
        _initialized = false;
      }
    } else {
      _initialized = true; // 在测试/其他平台保持就绪状态以供单测模拟
    }
  }

  /// 处理来自桌面原生层的 SMTC / Now Playing 与硬件按键事件
  Future<dynamic> _handleNativeMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onButtonPressed':
        final String? button = call.arguments is Map
            ? call.arguments['button']?.toString()
            : call.arguments?.toString();
        if (button != null) {
          switch (button.toLowerCase()) {
            case 'play':
              _onActionCallback?.call(SmtcButtonAction.play);
              break;
            case 'pause':
              _onActionCallback?.call(SmtcButtonAction.pause);
              break;
            case 'toggleplay':
              _onActionCallback?.call(SmtcButtonAction.togglePlay);
              break;
            case 'next':
              _onActionCallback?.call(SmtcButtonAction.next);
              break;
            case 'previous':
              _onActionCallback?.call(SmtcButtonAction.previous);
              break;
            case 'stop':
              _onActionCallback?.call(SmtcButtonAction.stop);
              break;
          }
        }
        return true;

      case 'onSeekRequested':
        final dynamic rawPos = call.arguments is Map
            ? call.arguments['positionMs']
            : call.arguments;
        final int? positionMs = rawPos is int
            ? rawPos
            : (rawPos is num ? rawPos.toInt() : null);
        if (positionMs != null && _onSeekCallback != null) {
          _onSeekCallback!(Duration(milliseconds: positionMs));
        }
        return true;

      default:
        return null;
    }
  }

  /// 向系统媒体中心推送歌曲元数据（曲名、歌手、专辑、封面图）
  Future<void> updateMetadata(Track track) async {
    _lastTrack = track;
    if (!_isSupportedPlatform) return;

    try {
      await _channel.invokeMethod('updateMetadata', {
        'id': track.id,
        'title': track.title,
        'artist': track.artist,
        'album': track.album,
        'durationMs': track.duration.inMilliseconds,
        'coverUrl': track.coverUrl,
      });
    } catch (e) {
      debugPrint('[WindowsSmtcService] updateMetadata 失败或受限: $e');
    }
  }

  /// 向系统媒体中心同步播放状态（Playing / Paused）
  Future<void> updatePlaybackState(bool isPlaying) async {
    _lastIsPlaying = isPlaying;
    if (!_isSupportedPlatform) return;

    try {
      await _channel.invokeMethod('updatePlaybackState', {
        'isPlaying': isPlaying,
      });
    } catch (e) {
      debugPrint('[WindowsSmtcService] updatePlaybackState 失败或受限: $e');
    }
  }

  /// 向系统媒体中心同步进度时间轴
  Future<void> updateTimeline(Duration position, Duration duration) async {
    _lastPosition = position;
    _lastDuration = duration;
    if (!_isSupportedPlatform) return;

    try {
      await _channel.invokeMethod('updateTimeline', {
        'positionMs': position.inMilliseconds,
        'durationMs': duration.inMilliseconds,
      });
    } catch (e) {
      debugPrint('[WindowsSmtcService] updateTimeline 失败或受限: $e');
    }
  }

  /// 向系统媒体中心同步实时歌词行（支持锁屏/状态栏歌词，关闭或空词时恢复原曲元数据）
  Future<void> updateLyricLine(
    String lyric, {
    String nextLine = '',
    bool lockscreenEnabled = true,
    Track? track,
  }) async {
    final clean = lyric.trim();
    if (_lastLyricLine == clean &&
        _lastLockscreenLyricEnabled == lockscreenEnabled) {
      return;
    }
    _lastLyricLine = clean;
    _lastLockscreenLyricEnabled = lockscreenEnabled;
    if (track != null) {
      _lastTrack = track;
    }
    if (!_isSupportedPlatform) return;

    try {
      final activeTrack = track ?? _lastTrack;
      await _channel.invokeMethod('updateLyricLine', {
        'lyric': clean,
        'nextLine': nextLine.trim(),
        'enabled': lockscreenEnabled,
        if (activeTrack != null) ...{
          'title': activeTrack.title,
          'artist': activeTrack.artist,
          'album': activeTrack.album,
        },
      });
    } catch (e) {
      debugPrint('[WindowsSmtcService] updateLyricLine 失败或受限: $e');
    }
  }

  /// 清除当前系统媒体中心状态
  Future<void> clear() async {
    _lastTrack = null;
    _lastIsPlaying = false;
    _lastPosition = Duration.zero;
    _lastDuration = Duration.zero;
    _lastLyricLine = null;
    _lastLockscreenLyricEnabled = null;

    if (!_isSupportedPlatform) return;

    try {
      await _channel.invokeMethod('clear');
    } catch (e) {
      debugPrint('[WindowsSmtcService] clear 失败或受限: $e');
    }
  }

  /// 释放服务资源
  void dispose() {
    _channel.setMethodCallHandler(null);
    _onActionCallback = null;
    _onSeekCallback = null;
    _initialized = false;
  }
}
