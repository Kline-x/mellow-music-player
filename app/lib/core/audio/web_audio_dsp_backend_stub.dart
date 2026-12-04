import 'dart:async';
import 'player_backend.dart';

/// 非 Web 平台（Android / iOS / macOS / Windows / Linux / Test VM）安全占位实现
/// 确保通过标准条件导出在非 Web 平台零编译错误、零 js_interop 依赖。
class WebAudioDspBackend implements NativeMediaEventBackend {
  static bool get isSupported => false;

  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _completeController = StreamController<void>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _mediaButtonController = StreamController<String>.broadcast();
  final _seekToController = StreamController<Duration>.broadcast();

  @override
  Stream<Duration> get onPositionChanged => _positionController.stream;

  @override
  Stream<Duration> get onDurationChanged => _durationController.stream;

  @override
  Stream<bool> get onPlayingChanged => _playingController.stream;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Stream<String> get onPlaybackError => _errorController.stream;

  @override
  Stream<String> get onMediaButton => _mediaButtonController.stream;

  @override
  Stream<Duration> get onSeekTo => _seekToController.stream;

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  Future<void> stop() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setVolume(double volume) async {}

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
    await _positionController.close();
    await _durationController.close();
    await _playingController.close();
    await _completeController.close();
    await _errorController.close();
    await _mediaButtonController.close();
    await _seekToController.close();
  }
}
