import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:audioplayers/audioplayers.dart';

/// 播放器底层驱动抽象接口
abstract class AudioPlayerBackend {
  Stream<Duration> get onPositionChanged;
  Stream<Duration> get onDurationChanged;
  Stream<bool> get onPlayingChanged;
  Stream<void> get onPlayerComplete;

  Future<void> play(String uri, {Map<String, String>? headers});
  Future<void> pause();
  Future<void> resume();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> dispose();

  /// 应用实时声学音效 DSP 参数（10 段均衡器 + 重低音 + 3D 空间环绕）
  Future<void> applyAudioEffects({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {}

  /// 同步当前播放曲目元数据与播放状态到原生系统媒体中心/超级岛/灵动岛
  Future<void> updateNowPlayingMetadata({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String coverUrl,
    required int durationMs,
    required int positionMs,
    required bool isPlaying,
  }) async {}

  /// 同步当前活跃歌词文本到原生通知栏/状态栏歌词通道
  Future<void> updateLyricLine(String lyric) async {}

  /// 清除原生媒体会话与系统浮窗/通知栏状态
  Future<void> clearNowPlaying() async {}
}

/// 原生媒体控制回调与播放错误事件扩展接口
abstract interface class NativeMediaEventBackend implements AudioPlayerBackend {
  Stream<String> get onMediaButton;
  Stream<Duration> get onSeekTo;
  Stream<String> get onPlaybackError;
}

bool _isBlockedTestAudioUrl(String uri) {
  return uri.contains('stream.internal.testing') ||
      uri.contains('stream.mellowmusic.io') ||
      uri.contains('custom-cdn');
}

/// 真实物理音频驱动 (基于 audioplayers 全平台物理声卡输出)
class RealAudioPlayerBackend implements AudioPlayerBackend {
  final AudioPlayer _player = AudioPlayer();

  RealAudioPlayerBackend() {
    _initAudioContext();
  }

  void _initAudioContext() {
    if (kIsWeb) return;
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        AudioPlayer.global.setAudioContext(AudioContext(
          android: const AudioContextAndroid(
            isSpeakerphoneOn: false,
            stayAwake: true,
            contentType: AndroidContentType.music,
            usageType: AndroidUsageType.media,
            audioFocus: AndroidAudioFocus.gain,
          ),
          iOS: AudioContextIOS(
            category: AVAudioSessionCategory.playback,
            options: const {},
          ),
        ));
      }
    } catch (e) {
      debugPrint('[RealAudioPlayerBackend] 初始化 AudioContext 失败: $e');
    }
  }

  @override
  Stream<Duration> get onPositionChanged => _player.onPositionChanged;

  @override
  Stream<Duration> get onDurationChanged => _player.onDurationChanged;

  @override
  Stream<bool> get onPlayingChanged =>
      _player.onPlayerStateChanged.map((s) => s == PlayerState.playing);

  @override
  Stream<void> get onPlayerComplete => _player.onPlayerComplete;

  bool _hasSource = false;

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    _hasSource = false; // 切歌与准备期间置为false，静默避让seek竞态
    if (_isBlockedTestAudioUrl(uri)) {
      throw ArgumentError('非法音频直链: 拦截到测试占位或捏造直链，物理声卡拒绝输出: $uri');
    }
    try {
      try {
        await _player.stop();
      } catch (_) {}
      if (uri.startsWith('http://') || uri.startsWith('https://')) {
        await _player.play(UrlSource(uri));
      } else {
        await _player.play(DeviceFileSource(uri));
      }
      _hasSource = true; // 真正准备完毕并进入播放状态后才允许seek
    } catch (e) {
      _hasSource = false;
      debugPrint('[RealAudioPlayerBackend] 物理声卡播放异常: $e, 目标直链: $uri');
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    await _player.pause();
  }

  @override
  Future<void> resume() async {
    await _player.resume();
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_hasSource) return;
    if (_player.state == PlayerState.stopped) return;
    try {
      await _player.seek(position);
    } catch (e) {
      debugPrint('[RealAudioPlayerBackend] seek exception handled: $e');
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    await _player.setVolume(volume);
  }

  @override
  Future<void> applyAudioEffects({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {}

  @override
  Future<void> updateNowPlayingMetadata({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String coverUrl,
    required int durationMs,
    required int positionMs,
    required bool isPlaying,
  }) async {}

  @override
  Future<void> updateLyricLine(String lyric) async {}

  @override
  Future<void> clearNowPlaying() async {}

  @override
  Future<void> dispose() async {
    _hasSource = false;
    await _player.dispose();
  }
}

/// 原生 MethodChannel 统一声学播放后端基类（封装方法调用、回调解包与可选回退）
abstract class _MethodChannelAudioBackend
    implements AudioPlayerBackend, NativeMediaEventBackend {
  final MethodChannel _channel;
  final bool allowFallback;
  final String tag;

  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _completeController = StreamController<void>.broadcast();
  final _mediaButtonController = StreamController<String>.broadcast();
  final _seekToController = StreamController<Duration>.broadcast();
  final _playbackErrorController = StreamController<String>.broadcast();

  RealAudioPlayerBackend? _fallback;
  StreamSubscription<Duration>? _fbPosSub;
  StreamSubscription<Duration>? _fbDurSub;
  StreamSubscription<bool>? _fbPlaySub;
  StreamSubscription<void>? _fbCompleteSub;
  bool _nativeUnavailable = false;
  bool _usingFallback = false;
  bool _disposed = false;

  _MethodChannelAudioBackend({
    required String channelName,
    required this.allowFallback,
    required this.tag,
  }) : _channel = MethodChannel(channelName) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  bool get isUsingFallback => _usingFallback;

  @override
  Stream<Duration> get onPositionChanged => _positionController.stream;

  @override
  Stream<Duration> get onDurationChanged => _durationController.stream;

  @override
  Stream<bool> get onPlayingChanged => _playingController.stream;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Stream<String> get onMediaButton => _mediaButtonController.stream;

  @override
  Stream<Duration> get onSeekTo => _seekToController.stream;

  @override
  Stream<String> get onPlaybackError => _playbackErrorController.stream;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    switch (call.method) {
      case 'onPositionChanged':
        final ms = _extractInt(call.arguments, const ['positionMs', 'position']);
        if (ms != null && ms >= 0 && !_usingFallback) {
          _positionController.add(Duration(milliseconds: ms));
        }
        return true;
      case 'onDurationChanged':
        final ms = _extractInt(call.arguments, const ['durationMs', 'duration']);
        if (ms != null && ms >= 0 && !_usingFallback) {
          _durationController.add(Duration(milliseconds: ms));
        }
        return true;
      case 'onPlayingChanged':
        final playing = _extractBool(call.arguments, const ['isPlaying', 'playing']);
        if (playing != null && !_usingFallback) {
          _playingController.add(playing);
        }
        return true;
      case 'onPlayerComplete':
        if (!_usingFallback) {
          _completeController.add(null);
        }
        return true;
      case 'onMediaButton':
        final action = _extractString(call.arguments, const ['action', 'button']);
        if (action != null && action.isNotEmpty) {
          _mediaButtonController.add(action.toLowerCase());
        }
        return true;
      case 'onSeekTo':
        final ms = _extractInt(call.arguments, const ['positionMs', 'position']);
        if (ms != null && ms >= 0) {
          _seekToController.add(Duration(milliseconds: ms));
        }
        return true;
      case 'onPlaybackError':
        final msg = _extractString(call.arguments, const ['message', 'error', 'code']);
        if (msg != null && msg.isNotEmpty) {
          _playbackErrorController.add(msg);
        }
        return true;
      default:
        return null;
    }
  }

  static int? _extractInt(dynamic args, List<String> keys) {
    if (args is int) return args;
    if (args is num) return args.toInt();
    if (args is Map) {
      for (final k in keys) {
        final v = args[k];
        if (v is num) return v.toInt();
        if (v is String) {
          final parsed = int.tryParse(v);
          if (parsed != null) return parsed;
        }
      }
    }
    return null;
  }

  static bool? _extractBool(dynamic args, List<String> keys) {
    if (args is bool) return args;
    if (args is Map) {
      for (final k in keys) {
        final v = args[k];
        if (v is bool) return v;
      }
    }
    return null;
  }

  static String? _extractString(dynamic args, List<String> keys) {
    if (args is String) return args;
    if (args is Map) {
      for (final k in keys) {
        final v = args[k];
        if (v != null) return v.toString();
      }
    }
    return null;
  }

  RealAudioPlayerBackend _activateFallback() {
    _usingFallback = true;
    if (_fallback == null) {
      final fb = RealAudioPlayerBackend();
      _fallback = fb;
      _fbPosSub = fb.onPositionChanged.listen((p) {
        if (_usingFallback && !_disposed) _positionController.add(p);
      });
      _fbDurSub = fb.onDurationChanged.listen((d) {
        if (_usingFallback && !_disposed) _durationController.add(d);
      });
      _fbPlaySub = fb.onPlayingChanged.listen((playing) {
        if (_usingFallback && !_disposed) _playingController.add(playing);
      });
      _fbCompleteSub = fb.onPlayerComplete.listen((_) {
        if (_usingFallback && !_disposed) _completeController.add(null);
      });
    }
    return _fallback!;
  }

  Future<bool> _checkNativeAvailability() async {
    if (_nativeUnavailable) return false;
    if (!allowFallback) return true;
    try {
      final available = await _channel.invokeMethod<bool>('isAvailable');
      if (available == false) {
        _nativeUnavailable = true;
        return false;
      }
    } on MissingPluginException {
      // 未实现 isAvailable 探测接口时继续尝试核心播放接口
    } catch (e) {
      debugPrint('[$tag] 检测原生可用性异常: $e');
    }
    return true;
  }

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    if (_isBlockedTestAudioUrl(uri)) {
      throw ArgumentError('非法音频直链: 拦截到测试占位或捏造直链，物理声卡拒绝输出: $uri');
    }

    if (!await _checkNativeAvailability()) {
      await _activateFallback().play(uri, headers: headers);
      return;
    }

    final cleanHeaders = (headers != null && headers.isNotEmpty)
        ? Map<String, String>.from(headers)
        : null;

    try {
      _usingFallback = false;
      await _channel.invokeMethod('play', {
        'url': uri,
        if (cleanHeaders != null) 'headers': cleanHeaders,
      });
    } on MissingPluginException catch (e) {
      debugPrint('[$tag] 原生音频通道未注册，切换回退后端: $e');
      _nativeUnavailable = true;
      await _activateFallback().play(uri, headers: cleanHeaders);
    } on PlatformException catch (e) {
      final code = e.code.toUpperCase();
      if (allowFallback &&
          (code.contains('UNAVAILABLE') || code.contains('NOT_SUPPORTED') || code.contains('INIT_FAILED'))) {
        debugPrint('[$tag] 原生音频引擎不可用 ($code)，回退至 RealAudioPlayerBackend: ${e.message}');
        _nativeUnavailable = true;
        await _activateFallback().play(uri, headers: cleanHeaders);
        return;
      }
      rethrow;
    }
  }

  @override
  Future<void> pause() async {
    if (_usingFallback && _fallback != null) {
      await _fallback!.pause();
      return;
    }
    try {
      await _channel.invokeMethod('pause');
    } on MissingPluginException {
      await _fallback?.pause();
    }
  }

  @override
  Future<void> resume() async {
    if (_usingFallback && _fallback != null) {
      await _fallback!.resume();
      return;
    }
    try {
      await _channel.invokeMethod('resume');
    } on MissingPluginException {
      await _fallback?.resume();
    }
  }

  Future<void> stop() async {
    if (_usingFallback && _fallback != null) {
      await _fallback!.pause();
      return;
    }
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {}
  }

  @override
  Future<void> seek(Duration position) async {
    if (_usingFallback && _fallback != null) {
      await _fallback!.seek(position);
      return;
    }
    try {
      await _channel.invokeMethod('seek', {'positionMs': position.inMilliseconds});
    } on MissingPluginException {
      await _fallback?.seek(position);
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    final safeVolume = volume.clamp(0.0, 1.0);
    if (_usingFallback && _fallback != null) {
      await _fallback!.setVolume(safeVolume);
      return;
    }
    try {
      await _channel.invokeMethod('setVolume', {'volume': safeVolume});
    } on MissingPluginException {
      await _fallback?.setVolume(safeVolume);
    }
  }

  @override
  Future<void> applyAudioEffects({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {
    if (_nativeUnavailable) return;
    final normalizedBands = List<double>.generate(
      10,
      (i) => i < bandGainsDb.length ? bandGainsDb[i].clamp(-12.0, 12.0) : 0.0,
    );
    try {
      await _channel.invokeMethod('applyAudioEffects', {
        'enabled': enabled,
        'bandGainsDb': normalizedBands,
        'bassBoost': bassBoost.clamp(0.0, 1.0),
        'spatializer': spatializer.clamp(0.0, 1.0),
      });
    } catch (e) {
      debugPrint('[$tag] 下发实时音效参数忽略异常: $e');
    }
  }

  @override
  Future<void> updateNowPlayingMetadata({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String coverUrl,
    required int durationMs,
    required int positionMs,
    required bool isPlaying,
  }) async {
    try {
      await _channel.invokeMethod('updateNowPlaying', {
        'trackId': trackId,
        'title': title,
        'artist': artist,
        'album': album,
        'coverUrl': coverUrl,
        'durationMs': durationMs,
        'positionMs': positionMs,
        'isPlaying': isPlaying,
      });
    } catch (e) {
      debugPrint('[$tag] 更新系统媒体信息忽略异常: $e');
    }
  }

  @override
  Future<void> updateLyricLine(String lyric) async {
    try {
      await _channel.invokeMethod('updateLyricLine', {'lyric': lyric});
    } catch (e) {
      debugPrint('[$tag] 同步通知栏歌词忽略异常: $e');
    }
  }

  @override
  Future<void> clearNowPlaying() async {
    try {
      await _channel.invokeMethod('clearNowPlaying');
    } catch (e) {
      debugPrint('[$tag] 清除系统媒体信息忽略异常: $e');
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    await stop();
    await _fbPosSub?.cancel();
    await _fbDurSub?.cancel();
    await _fbPlaySub?.cancel();
    await _fbCompleteSub?.cancel();
    await _fallback?.dispose();
    await _positionController.close();
    await _durationController.close();
    await _playingController.close();
    await _completeController.close();
    await _mediaButtonController.close();
    await _seekToController.close();
    await _playbackErrorController.close();
  }
}

/// Android 原生播放、硬件 DSP 与系统媒体会话/超级岛通道后端
class AndroidNativeAudioBackend extends _MethodChannelAudioBackend {
  static const String channelName = 'com.kline.mellow_music/android_audio';

  AndroidNativeAudioBackend()
      : super(
          channelName: channelName,
          allowFallback: false,
          tag: 'AndroidNativeAudioBackend',
        );
}

/// Apple (macOS & iOS) 原生 AVPlayer + MTAudioProcessingTap DSP 与 Now Playing 通道后端
class AppleNativeAudioBackend extends _MethodChannelAudioBackend {
  static const String channelName = 'com.kline.mellow_music/apple_audio';

  AppleNativeAudioBackend()
      : super(
          channelName: channelName,
          allowFallback: true,
          tag: 'AppleNativeAudioBackend',
        );
}

/// Windows 原生 Media Foundation + XAudio2 DSP 通道后端
class WinNativeAudioBackend extends _MethodChannelAudioBackend {
  static const String channelName = 'com.kline.mellow_music/win_audio';

  WinNativeAudioBackend()
      : super(
          channelName: channelName,
          allowFallback: true,
          tag: 'WinNativeAudioBackend',
        );
}

/// Linux 原生 GStreamer 实时均衡器与音频通道后端
class LinuxNativeAudioBackend extends _MethodChannelAudioBackend {
  static const String channelName = 'com.kline.mellow_music/linux_audio';

  LinuxNativeAudioBackend()
      : super(
          channelName: channelName,
          allowFallback: true,
          tag: 'LinuxNativeAudioBackend',
        );
}

/// 内存轻量化状态驱动 (用于单测与无头环境)
class InMemoryAudioPlayerBackend
    implements AudioPlayerBackend, NativeMediaEventBackend {
  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _completeController = StreamController<void>.broadcast();
  final _mediaButtonController = StreamController<String>.broadcast();
  final _seekToController = StreamController<Duration>.broadcast();
  final _playbackErrorController = StreamController<String>.broadcast();

  Duration _position = Duration.zero;
  final Duration _duration = const Duration(minutes: 3, seconds: 30);
  bool _isPlaying = false;
  double _volume = 1.0;

  // 以下状态记录便于单元测试校验音效、请求头透传、元数据与歌词联动
  Map<String, dynamic>? lastAppliedEffects;
  Map<String, dynamic>? lastNowPlayingMetadata;
  String? lastPlayedUri;
  Map<String, String>? lastPlayHeaders;
  String? lastLyricLine;
  int clearNowPlayingCalls = 0;

  Duration get position => _position;
  Duration get duration => _duration;
  bool get isPlaying => _isPlaying;
  double get volume => _volume;

  @override
  Stream<Duration> get onPositionChanged => _positionController.stream;

  @override
  Stream<Duration> get onDurationChanged => _durationController.stream;

  @override
  Stream<bool> get onPlayingChanged => _playingController.stream;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Stream<String> get onMediaButton => _mediaButtonController.stream;

  @override
  Stream<Duration> get onSeekTo => _seekToController.stream;

  @override
  Stream<String> get onPlaybackError => _playbackErrorController.stream;

  @visibleForTesting
  void emitMediaButton(String action) => _mediaButtonController.add(action.toLowerCase());

  @visibleForTesting
  void emitSeekTo(Duration pos) => _seekToController.add(pos);

  @visibleForTesting
  void emitPlaybackError(String message) => _playbackErrorController.add(message);

  @visibleForTesting
  void emitPosition(Duration pos) {
    _position = pos;
    _positionController.add(pos);
  }

  @visibleForTesting
  void emitPlaying(bool playing) {
    _isPlaying = playing;
    _playingController.add(playing);
  }

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    lastPlayedUri = uri;
    lastPlayHeaders = headers != null ? Map<String, String>.from(headers) : null;
    _isPlaying = true;
    _position = Duration.zero;
    _playingController.add(true);
    _positionController.add(Duration.zero);
    _durationController.add(_duration);
  }

  @override
  Future<void> pause() async {
    _isPlaying = false;
    _playingController.add(false);
  }

  @override
  Future<void> resume() async {
    _isPlaying = true;
    _playingController.add(true);
  }

  @override
  Future<void> seek(Duration position) async {
    _position = position;
    _positionController.add(position);
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
  }

  @override
  Future<void> applyAudioEffects({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {
    lastAppliedEffects = {
      'enabled': enabled,
      'bandGainsDb': List<double>.from(bandGainsDb),
      'bassBoost': bassBoost,
      'spatializer': spatializer,
    };
  }

  @override
  Future<void> updateNowPlayingMetadata({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String coverUrl,
    required int durationMs,
    required int positionMs,
    required bool isPlaying,
  }) async {
    lastNowPlayingMetadata = {
      'trackId': trackId,
      'title': title,
      'artist': artist,
      'album': album,
      'coverUrl': coverUrl,
      'durationMs': durationMs,
      'positionMs': positionMs,
      'isPlaying': isPlaying,
    };
  }

  @override
  Future<void> updateLyricLine(String lyric) async {
    lastLyricLine = lyric;
  }

  @override
  Future<void> clearNowPlaying() async {
    clearNowPlayingCalls++;
    lastNowPlayingMetadata = null;
  }

  @override
  Future<void> dispose() async {
    await _positionController.close();
    await _durationController.close();
    await _playingController.close();
    await _completeController.close();
    await _mediaButtonController.close();
    await _seekToController.close();
    await _playbackErrorController.close();
  }
}

/// 智能自适应音频后端工厂
class AudioPlayerBackendFactory {
  static AudioPlayerBackend? defaultMockBackend;

  /// 预留 Web 端实时 DSP 后端构建注入钩子（便于后续集成对接 WebAudioDspBackend）
  static AudioPlayerBackend Function()? webDspBackendBuilder;

  static AudioPlayerBackend create() {
    if (defaultMockBackend != null) {
      return defaultMockBackend!;
    }

    bool isTestEnv = false;
    try {
      if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
        isTestEnv = true;
      }
    } catch (_) {}

    if (isTestEnv) {
      return InMemoryAudioPlayerBackend();
    }

    if (kIsWeb) {
      if (webDspBackendBuilder != null) {
        try {
          return webDspBackendBuilder!();
        } catch (e) {
          debugPrint('[AudioPlayerBackendFactory] Web DSP 后端构建异常，回退默认音频后端: $e');
        }
      }
      return RealAudioPlayerBackend();
    }

    try {
      if (Platform.isAndroid) {
        return AndroidNativeAudioBackend();
      }
      if (Platform.isIOS || Platform.isMacOS) {
        return AppleNativeAudioBackend();
      }
      if (Platform.isWindows) {
        return WinNativeAudioBackend();
      }
      if (Platform.isLinux) {
        return LinuxNativeAudioBackend();
      }
      return RealAudioPlayerBackend();
    } catch (e) {
      debugPrint('[AudioPlayerBackendFactory] 物理音频通道初始化异常，回退至内存驱动: $e');
      return InMemoryAudioPlayerBackend();
    }
  }
}
