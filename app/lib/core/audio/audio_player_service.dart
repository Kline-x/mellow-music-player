import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'track_model.dart';
import 'player_backend.dart';
import 'windows_smtc_service.dart';
import 'windows_tray_service.dart';
import 'local_music_service.dart';
import 'equalizer_manager.dart';
import '../sources/daily_recommend_service.dart';
import '../sources/online_music_service.dart';
import '../sources/lx_script_sandbox.dart';
import '../sources/lx_source_model.dart';
import '../storage/storage_service.dart';
import '../window/desktop_floating_lyric_service.dart';

/// 播放循环模式
enum PlaybackMode {
  sequence('列表循环'),
  singleLoop('单曲循环'),
  shuffle('随机漫游');

  final String label;
  const PlaybackMode(this.label);
}

/// 播放器核心业务与状态管理服务 (原子会话状态机 + 原生音效与系统媒体协同 + 持久化快照)
class AudioPlayerService extends ChangeNotifier {
  static const String _prefsBlockedTrackIdsKey = 'mellow_blocked_track_ids_v1';
  static const String _prefsQueueSnapshotKey = 'mellow_last_queue_snapshot_v1';
  static const int _maxPersistedQueueTracks = 80;
  static const Duration _positionNotifyThrottle = Duration(milliseconds: 100);
  static const MethodChannel _androidAudioChannel =
      MethodChannel('com.kline.mellow_music/android_audio');

  final AudioPlayerBackend _backend;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<String>? _mediaButtonSub;
  StreamSubscription<Duration>? _nativeSeekSub;
  StreamSubscription<String>? _playbackErrorSub;

  /// 真机与正式客户端初始曲库绝对纯净 (零 Mock 数据)，仅在离线单测模式保留测试夹具
  static bool get isRunningInTest =>
      !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');

  final List<Track> _playlist = isRunningInTest ? List.from(mockPresetTracks) : [];
  final List<Track> _playHistory = [];
  final Set<String> _favoriteIds = {};
  final Map<String, Track> _cachedFavoriteTracks = {};
  final List<ImportedPlaylist> _importedPlaylists = [];
  final Set<String> _blockedTrackIds = {};

  /// 高频播放进度可监听对象（>=100ms 节流，避免全树重绘）
  final ValueNotifier<Duration> positionListenable = ValueNotifier<Duration>(Duration.zero);

  /// 睡眠定时剩余倒计时可监听对象（每秒仅更新局部监听者，不触发全局 rebuild）
  final ValueNotifier<Duration?> sleepRemainingListenable = ValueNotifier<Duration?>(null);

  /// 当前活跃歌词文本可监听对象（切行时更新）
  final ValueNotifier<String> currentLyricLineListenable = ValueNotifier<String>('');

  int _currentIndex = 0;
  bool _isPlaying = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  PlaybackMode _mode = PlaybackMode.sequence;
  double _volume = 0.85;
  double? _duckVolume;

  /// Fisher-Yates 随机播放序列与历史游标
  List<int> _shuffledOrder = [];
  int _shuffleCursor = -1;

  /// 冷启动恢复的待定位播放断点（仅首次起播自动消费一次）
  Duration? _pendingRestorePosition;
  DateTime _lastPositionPersistTime = DateTime.fromMillisecondsSinceEpoch(0);
  String? _preResolvedTrackKey;
  CancelToken? _preResolveCancelToken;

  Timer? _sleepTimer;
  int? _sleepTimerMinutes;
  int _sleepTimerRemainingSeconds = 0;
  bool _pauseAfterCurrent = false;
  String? _playbackNotice;
  Timer? _playbackNoticeTimer;
  Timer? _autoSkipTimer;
  int _consecutiveFailures = 0;
  bool _isSwitchingSource = false;

  /// 当前正在执行切歌/起播过渡的会话事务 ID（仅该会话尚未完成前的瞬时尾音 paused 事件可忽略）
  int? _transitioningSessionId;
  int? _preservePausedSessionId;
  CancelToken? _activeResolveCancelToken;
  String? _currentLoadedTrackId;
  DateTime _lastPositionNotifyTime = DateTime.fromMillisecondsSinceEpoch(0);
  Duration _lastNotifiedPosition = Duration.zero;
  DateTime? _seekGuardUntil;
  Duration? _lastSeekTarget;
  String? _activeLyricTrackId;
  int _activeLyricIndex = -1;
  bool _isLoadingLyrics = false;
  String? _loadingLyricsTrackId;
  int _lyricRequestGeneration = 0;
  AudioQuality _observedPreferredQuality =
      LxSourceEngine.instance.preferredQuality;
  String _observedActiveSourceId = LxSourceEngine.instance.activeSourceId;
  bool _notifPermPromptScheduled = false;
  bool _globalIslandOverlayEnabled = false;
  bool _isVivoFamilyDevice = false;
  bool _hasOverlayPermission = false;
  bool _isUpdatingGlobalIsland = false;
  int _globalIslandOpId = 0;
  int _globalIslandRefreshId = 0;
  bool _isDisposed = false;
  bool get isDisposed => _isDisposed;

  bool get globalIslandOverlayEnabled => _globalIslandOverlayEnabled;
  bool get isVivoFamilyDevice => _isVivoFamilyDevice;
  bool get hasOverlayPermission => _hasOverlayPermission;

  bool get _isAndroidGlobalIslandSupported {
    if (kIsWeb) return false;
    if (Platform.isAndroid) return true;
    return isRunningInTest &&
        debugDefaultTargetPlatformOverride == TargetPlatform.android;
  }

  /// 当前曲目是否正在异步加载歌词中
  bool get isLoadingLyrics => _isLoadingLyrics;

  void _setLyricsLoading(bool loading, {String? trackId}) {
    if (_isDisposed) return;
    final nextTrackId = loading ? trackId : null;
    if (_isLoadingLyrics == loading && _loadingLyricsTrackId == nextTrackId) {
      return;
    }
    _isLoadingLyrics = loading;
    _loadingLyricsTrackId = nextTrackId;
    notifyListeners();
  }

  bool get _usesSystemMediaVolumeOnly {
    if (kIsWeb) return false;
    // Flutter test runner 未显式覆盖平台时 defaultTargetPlatform 默认模拟为 Android，
    // 会误伤通用音量与持久化单测；真机运行或测试显式设定 TargetPlatform.android/.iOS 时生效。
    if (isRunningInTest && debugDefaultTargetPlatformOverride == null) {
      return false;
    }
    return defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
  }

  /// 曲目是否正在缓冲解析或切源加载中
  bool get isLoadingTrack =>
      _transitioningSessionId != null || _isSwitchingSource;

  void _updateLoadingState(void Function() mutate) {
    final before = isLoadingTrack;
    mutate();
    if (!_isDisposed && before != isLoadingTrack) {
      notifyListeners();
    }
  }

  @override
  void notifyListeners() {
    if (_isDisposed) return;
    super.notifyListeners();
  }

  // Getters
  List<Track> get playlist => List.unmodifiable(_playlist);
  List<Track> get playHistory => List.unmodifiable(_playHistory);
  Set<String> get favoriteIds => Set.unmodifiable(_favoriteIds);
  Set<String> get blockedTrackIds => Set.unmodifiable(_blockedTrackIds);
  bool isTrackBlocked(String trackId) => _blockedTrackIds.contains(trackId);
  int get currentIndex => _currentIndex;
  Duration get position => _position;
  Duration get currentPosition => _position;
  Duration get duration => _duration > Duration.zero ? _duration : (currentTrack?.duration ?? Duration.zero);
  bool get isPlaying => _isPlaying;
  PlaybackMode get playbackMode => _mode;
  double get volume => _duckVolume ?? _volume;
  double get baseVolume => _volume;
  int? get sleepTimerMinutes => _sleepTimerMinutes;
  int get sleepTimerRemainingSeconds => _sleepTimerRemainingSeconds;
  bool get pauseAfterCurrent => _pauseAfterCurrent;
  String? get playbackNotice => _playbackNotice;

  AudioQuality? _actualQuality;
  AudioQuality? get actualQuality => _actualQuality;

  static String _formatQualityLabel(AudioQuality quality) {
    switch (quality) {
      case AudioQuality.flac24bit:
        return 'Hi-Res · 24bit';
      case AudioQuality.flac:
        return 'SQ · FLAC';
      case AudioQuality.k320k:
        return 'HQ · 320K';
      case AudioQuality.k128k:
        return '标准 · 128K';
    }
  }

  String get actualQualityLabel {
    if (currentTrack?.isPreview == true) {
      return 'AAC · 试听';
    }
    if (_actualQuality != null) {
      return _formatQualityLabel(_actualQuality!);
    }
    final preferred = LxSourceEngine.instance.preferredQuality;
    final url = currentTrack?.audioUrl ?? '';
    if (url.isEmpty) {
      return _formatQualityLabel(preferred);
    }
    return _formatQualityLabel(
      OnlineMusicService.inferQualityFromUrl(
        url,
        fallback: preferred,
      ),
    );
  }

  void _setPlaybackNotice(String message, {int autoDismissSeconds = 4}) {
    if (_isDisposed) return;
    _playbackNoticeTimer?.cancel();
    _playbackNotice = message;
    notifyListeners();
    if (autoDismissSeconds > 0) {
      _playbackNoticeTimer = Timer(Duration(seconds: autoDismissSeconds), () {
        if (_isDisposed) return;
        _playbackNotice = null;
        notifyListeners();
      });
    }
  }

  void clearPlaybackNotice() {
    if (_isDisposed) return;
    _playbackNoticeTimer?.cancel();
    if (_playbackNotice != null) {
      _playbackNotice = null;
      notifyListeners();
    }
  }

  List<ImportedPlaylist> get importedPlaylists => List.unmodifiable(_importedPlaylists);
  List<Track> get localTracks => LocalMusicService.instance.localTracks;
  List<String> get localDirectories => LocalMusicService.instance.scannedDirectories;

  Future<int> scanLocalDirectory(String path) async {
    final count = await LocalMusicService.instance.scanDirectory(path);
    notifyListeners();
    return count;
  }

  /// 扫描移动端/系统常见音乐存储路径
  Future<int> scanDeviceMusicDirectories() async {
    if (kIsWeb) return 0;
    int totalAdded = 0;
    final candidateDirs = [
      '/sdcard/Music',
      '/sdcard/Download',
      '/storage/emulated/0/Music',
      '/storage/emulated/0/Download',
    ];
    for (final d in candidateDirs) {
      if (Directory(d).existsSync()) {
        totalAdded += await LocalMusicService.instance.scanDirectory(d);
      }
    }
    notifyListeners();
    return totalAdded;
  }

  void addLocalTrack(Track track) {
    LocalMusicService.instance.addLocalTrack(track);
    notifyListeners();
  }

  void removeLocalTrack(String trackId) {
    LocalMusicService.instance.removeLocalTrack(trackId);
    notifyListeners();
  }

  void clearLocalTracks() {
    LocalMusicService.instance.clearLocalTracks();
    notifyListeners();
  }

  void playLocalMusic({int startIndex = 0}) {
    final list = localTracks;
    if (list.isEmpty) return;
    playPlaylist(list, startIndex: startIndex);
  }

  List<Track> get favoriteTracks {
    final list = <Track>[];
    final addedIds = <String>{};
    for (final id in _favoriteIds) {
      if (!addedIds.add(id)) continue;
      // 1. 优先从缓存实体中取
      if (_cachedFavoriteTracks.containsKey(id)) {
        list.add(_cachedFavoriteTracks[id]!.copyWith(isFavorite: true));
        continue;
      }
      // 2. 从当前待播列表中取
      final fromPl = _playlist.where((t) => t.id == id).firstOrNull;
      if (fromPl != null) {
        _cachedFavoriteTracks[id] = fromPl;
        list.add(fromPl.copyWith(isFavorite: true));
        continue;
      }
      // 3. 从全局已知曲库中查找
      final known = findKnownTrackById(id);
      if (known != null) {
        _cachedFavoriteTracks[id] = known;
        list.add(known.copyWith(isFavorite: true));
      }
    }
    return list;
  }

  Track? get currentTrack {
    if (_playlist.isEmpty || _currentIndex >= _playlist.length) return null;
    return _playlist[_currentIndex].copyWith(
      isFavorite: _favoriteIds.contains(_playlist[_currentIndex].id),
    );
  }

  double _lastNonZeroVolume = 0.8;
  int _playSessionId = 0;

  /// 测试/扩展注入的音源解析覆写钩子（默认走 OnlineMusicService.resolveAudioStream）
  @visibleForTesting
  Future<ResolvedAudioStream?> Function(
    Track track, {
    bool forceRefresh,
    CancelToken? cancelToken,
    Set<String>? excludedSources,
  })? streamResolverOverride;

  /// 单曲在当前会话内因播放失败或 30s 试听截断而自动排除的音源集合（切歌后按需保留防重复命中）
  final Map<String, Set<String>> _autoFailoverExcluded = {};
  bool _isAutoRecoveringTruncated = false;

  Future<ResolvedAudioStream?> _resolveStreamForPlay(
    Track track, {
    bool forceRefresh = false,
    CancelToken? cancelToken,
    Set<String>? excludedSources,
  }) {
    final override = streamResolverOverride;
    if (override != null) {
      return override(
        track,
        forceRefresh: forceRefresh,
        cancelToken: cancelToken,
        excludedSources: excludedSources,
      );
    }
    return OnlineMusicService.resolveAudioStream(
      track,
      forceRefresh: forceRefresh,
      cancelToken: cancelToken,
      excludedSources: excludedSources,
    );
  }

  AudioPlayerService({AudioPlayerBackend? backend})
      : _backend = backend ?? AudioPlayerBackendFactory.create() {
    _observedPreferredQuality = LxSourceEngine.instance.preferredQuality;
    _observedActiveSourceId = LxSourceEngine.instance.activeSourceId;
    LxSourceEngine.instance.addListener(_onLxSourceEngineChanged);
    _loadFromStorage();
    _initAudioListeners();
    _initEqualizerListener();
    _initSmtc();
    DesktopFloatingLyricService.instance.attachPlaybackController(
      owner: this,
      onPrevious: previous,
      onTogglePlay: togglePlay,
      onNext: next,
      onLockscreenLyricEnabledChanged: (_) {
        if (_isDisposed) return;
        _syncActiveLyricLine(_position, force: true);
        _syncNowPlayingMetadata(_isPlaying);
      },
    );
    WindowsTrayService.instance.init();
    unawaited(refreshGlobalIslandStatus());
  }

  void _updateGlobalIslandFields({
    bool? enabled,
    bool? isVivoFamily,
    bool? hasPermission,
  }) {
    if (_isDisposed) return;
    final nextEnabled = enabled ?? _globalIslandOverlayEnabled;
    final nextVivo = isVivoFamily ?? _isVivoFamilyDevice;
    final nextPerm = hasPermission ?? _hasOverlayPermission;
    if (nextEnabled == _globalIslandOverlayEnabled &&
        nextVivo == _isVivoFamilyDevice &&
        nextPerm == _hasOverlayPermission) {
      return;
    }
    _globalIslandOverlayEnabled = nextEnabled;
    _isVivoFamilyDevice = nextVivo;
    _hasOverlayPermission = nextPerm;
    notifyListeners();
  }

  /// 刷新并同步 Android 跨应用全局悬浮原子岛状态与权限（非 Android 平台安全空操作）
  Future<void> refreshGlobalIslandStatus() async {
    if (_isDisposed ||
        !_isAndroidGlobalIslandSupported ||
        _isUpdatingGlobalIsland) {
      return;
    }
    final refreshId = ++_globalIslandRefreshId;
    final startOpId = _globalIslandOpId;
    try {
      final info = await _androidAudioChannel
          .invokeMapMethod<String, dynamic>('getGlobalIslandInfo');
      if (_isDisposed ||
          _isUpdatingGlobalIsland ||
          refreshId != _globalIslandRefreshId ||
          startOpId != _globalIslandOpId ||
          info == null) {
        return;
      }

      final isVivo = info['isVivoFamily'] == true;
      final canDraw = info['canDrawOverlays'] == true;
      final nativeEnabled = info['enabled'] == true;
      final persisted =
          StorageService.instance.getGlobalIslandOverlayEnabled();

      late final bool targetEnabled;
      if (persisted == true) {
        targetEnabled = canDraw;
      } else if (persisted == false) {
        targetEnabled = false;
      } else {
        // 首次升级未手动设置：仅 vivo/iQOO 且已授悬浮窗权限时默认自动开启，避免与其他品牌原生岛叠影
        targetEnabled = isVivo && canDraw;
      }

      bool effectiveEnabled = targetEnabled;
      if (persisted != null || targetEnabled || nativeEnabled) {
        final syncOk = await _androidAudioChannel.invokeMethod<bool>(
          'setGlobalIslandEnabled',
          <String, dynamic>{'enabled': targetEnabled},
        );
        if (_isDisposed ||
            _isUpdatingGlobalIsland ||
            refreshId != _globalIslandRefreshId ||
            startOpId != _globalIslandOpId) {
          return;
        }
        if (targetEnabled && syncOk == false) {
          effectiveEnabled = false;
        }
      }

      _updateGlobalIslandFields(
        enabled: effectiveEnabled,
        isVivoFamily: isVivo,
        hasPermission: canDraw,
      );
    } catch (_) {
      // 兼容尚未挂载原生通道的无头测试或低版本运行环境
    }
  }

  /// 设置并持久化 Android 跨应用全局悬浮原子岛开关（开启且未授权时按需请求悬浮窗权限）
  Future<bool> setGlobalIslandOverlayEnabled(
    bool enabled, {
    bool requestPermissionIfNeeded = true,
  }) async {
    if (_isDisposed || !_isAndroidGlobalIslandSupported) return false;
    final opId = ++_globalIslandOpId;
    _isUpdatingGlobalIsland = true;

    try {
      if (!enabled) {
        await StorageService.instance.saveGlobalIslandOverlayEnabled(false);
        try {
          await _androidAudioChannel.invokeMethod<bool>(
            'setGlobalIslandEnabled',
            <String, dynamic>{'enabled': false},
          );
        } on MissingPluginException {
          // 兼容无原生插件的单测环境
        }
        if (_isDisposed || opId != _globalIslandOpId) return false;
        _updateGlobalIslandFields(enabled: false);
        return true;
      }

      bool canDraw =
          await _androidAudioChannel.invokeMethod<bool>('canDrawOverlays') ??
              false;
      if (_isDisposed || opId != _globalIslandOpId) return false;

      if (!canDraw && requestPermissionIfNeeded) {
        canDraw = await _androidAudioChannel
                .invokeMethod<bool>('requestOverlayPermission') ??
            false;
        if (_isDisposed || opId != _globalIslandOpId) return false;
      }

      if (!canDraw) {
        _updateGlobalIslandFields(
          enabled: false,
          hasPermission: false,
        );
        return false;
      }

      final nativeApplied = await _androidAudioChannel.invokeMethod<bool>(
        'setGlobalIslandEnabled',
        <String, dynamic>{'enabled': true},
      );
      if (_isDisposed || opId != _globalIslandOpId) return false;

      final success = nativeApplied ?? true;
      if (success) {
        await StorageService.instance.saveGlobalIslandOverlayEnabled(true);
      }
      _updateGlobalIslandFields(
        enabled: success,
        hasPermission: canDraw,
      );
      return success;
    } on MissingPluginException {
      return false;
    } catch (e) {
      debugPrint('[AudioPlayerService] 切换全局悬浮原子岛开关异常: $e');
      return false;
    } finally {
      if (opId == _globalIslandOpId) {
        _isUpdatingGlobalIsland = false;
      }
    }
  }

  void _clearQueuedOnlineAudioUrls({int? preserveIndex}) {
    bool changed = false;
    for (int i = 0; i < _playlist.length; i++) {
      if (preserveIndex != null && i == preserveIndex) continue;
      final item = _playlist[i];
      final isLocal = item.localPath != null && item.localPath!.isNotEmpty;
      if (!isLocal && (item.audioUrl?.isNotEmpty ?? false)) {
        _playlist[i] = item.copyWith(audioUrl: '');
        changed = true;
      }
    }
    if (changed) {
      _persistQueueSnapshot();
    }
  }

  void _onLxSourceEngineChanged() {
    if (_isDisposed) return;
    final engine = LxSourceEngine.instance;
    final nextQuality = engine.preferredQuality;
    final nextSourceId = engine.activeSourceId;
    final qualityChanged = nextQuality != _observedPreferredQuality;
    final sourceChanged = nextSourceId != _observedActiveSourceId;
    if (qualityChanged || sourceChanged) {
      _observedPreferredQuality = nextQuality;
      _observedActiveSourceId = nextSourceId;
      _preResolvedTrackKey = null;
      final preToken = _preResolveCancelToken;
      _preResolveCancelToken = null;
      if (preToken != null && !preToken.isCancelled) {
        preToken.cancel('音源或首选音质已变更，取消预解析');
      }
      if (qualityChanged) {
        final activeTrack = currentTrack;
        final isActiveLoaded = activeTrack != null &&
            (_isPlaying || _currentLoadedTrackId == activeTrack.id);
        _clearQueuedOnlineAudioUrls(
          preserveIndex: isActiveLoaded ? _currentIndex : null,
        );
      }
      notifyListeners();
    }
  }

  void _initEqualizerListener() {
    EqualizerManager.instance.addListener(_onEqualizerChanged);
    EqualizerManager.globalEffectsApplier = _applyEffectsToBackend;
    _updateActiveDspEngineLabel();
    _syncAudioEffectsToBackend();
  }

  void _onEqualizerChanged() {
    // 监听声学均衡器配置变更，联动通知状态刷新（参数本身已通过 globalEffectsApplier 下发至后端）
    notifyListeners();
  }

  Future<void> _applyEffectsToBackend({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {
    if (_isDisposed) return;
    try {
      await _backend.applyAudioEffects(
        enabled: enabled,
        bandGainsDb: bandGainsDb,
        bassBoost: bassBoost,
        spatializer: spatializer,
      );
    } catch (e) {
      debugPrint('[AudioPlayerService] 下发实时音效参数异常: $e');
    }
    _updateActiveDspEngineLabel();
  }

  void _syncAudioEffectsToBackend() {
    final eq = EqualizerManager.instance;
    unawaited(_applyEffectsToBackend(
      enabled: eq.isEnabled,
      bandGainsDb: eq.bandGains,
      bassBoost: eq.bassBoostStrength,
      spatializer: eq.spatializerStrength,
    ));
  }

  void _updateActiveDspEngineLabel() {
    if (_isDisposed) return;
    final backend = _backend;
    String? overrideLabel;
    if (backend is AndroidNativeAudioBackend) {
      overrideLabel = backend.isUsingFallback
          ? '标准音频直出（Android 原生 DSP 未就绪）'
          : 'Android 原生 PCM 浮点实时 DSP';
    } else if (backend is AppleNativeAudioBackend) {
      overrideLabel = backend.isUsingFallback
          ? '标准音频直出（Apple 原生 DSP 未就绪）'
          : 'Apple AVAudioEngine 实时音效';
    } else if (backend is WinNativeAudioBackend) {
      overrideLabel = backend.isUsingFallback
          ? '标准音频直出（Windows 原生 DSP 未就绪）'
          : 'Windows AudioSession 实时音效';
    } else if (backend is LinuxNativeAudioBackend) {
      overrideLabel = backend.isUsingFallback
          ? '标准音频直出（Linux 原生 DSP 未就绪）'
          : 'Linux GStreamer 实时均衡器';
    } else if (backend.runtimeType.toString().contains('WebAudioDsp')) {
      overrideLabel = 'Web Audio API 实时 DSP (10-Band Biquad)';
    }
    if (overrideLabel != null) {
      EqualizerManager.instance.setActiveDspEngineName(overrideLabel);
    }
  }

  void _initSmtc() {
    WindowsSmtcService.instance.init(
      onAction: (action) {
        switch (action) {
          case SmtcButtonAction.play:
            play();
            break;
          case SmtcButtonAction.pause:
            pause();
            break;
          case SmtcButtonAction.togglePlay:
            togglePlay();
            break;
          case SmtcButtonAction.next:
            next();
            break;
          case SmtcButtonAction.previous:
            previous();
            break;
          case SmtcButtonAction.stop:
            pause();
            seek(Duration.zero);
            break;
        }
      },
      onSeek: (pos) => seek(pos),
    );
  }

  void _loadFromStorage({bool restoreQueue = true}) {
    final storage = StorageService.instance;

    // 1. 恢复音量（Android/iOS 强制 100% 依赖系统媒体音量，固定内部增益为 1.0）
    if (_usesSystemMediaVolumeOnly) {
      _volume = 1.0;
      _lastNonZeroVolume = 1.0;
      _backend.setVolume(1.0);
    } else {
      final savedVolume = storage.getVolume();
      if (savedVolume != null) {
        _volume = savedVolume.clamp(0.0, 1.0);
        if (_volume > 0) _lastNonZeroVolume = _volume;
        _backend.setVolume(_volume);
      }
    }

    // 2. 恢复播放模式
    final savedMode = storage.getPlaybackMode();
    if (savedMode != null) {
      for (final m in PlaybackMode.values) {
        if (m.name == savedMode) {
          _mode = m;
          break;
        }
      }
    }

    // 3. 恢复红心收藏与实体 (带沙盒历史脏数据自动清洗升级守卫)
    final savedFavs = storage.getFavoriteIds();
    if (savedFavs != null) {
      _favoriteIds.clear();
      _favoriteIds.addAll(savedFavs);
    }
    final savedFavTracks = storage.getFavoriteTracks();
    if (savedFavTracks != null) {
      for (final t in savedFavTracks) {
        _cachedFavoriteTracks[t.id] = t;
      }
    }

    // 历史假数据升级自动清洗守卫：
    // 若尚未清洗过，且本地收藏只包含历史老预设 ID（如 track-1, track-3, track-5, track-6 或老预设4首），
    // 则彻底清空并持久化重置为干净状态，避免用户真机沙盒出现未收藏的默认4首歌。
    if (!storage.hasCleanedLegacyFavorites()) {
      const legacyMockIds = {'track-1', 'track-3', 'track-5', 'track-6', 'netease_160488', 'netease_1357375695', 'netease_448316848', 'netease_1330348068'};
      if (_favoriteIds.isNotEmpty && _favoriteIds.every((id) => legacyMockIds.contains(id))) {
        _favoriteIds.clear();
        _cachedFavoriteTracks.clear();
        storage.saveFavoriteIds(_favoriteIds);
        storage.saveFavoriteTracks([]);
      } else {
        final toRemove = _favoriteIds.where((id) => id.startsWith('track-')).toList();
        if (toRemove.isNotEmpty) {
          _favoriteIds.removeAll(toRemove);
          for (final rid in toRemove) {
            _cachedFavoriteTracks.remove(rid);
          }
          storage.saveFavoriteIds(_favoriteIds);
          storage.saveFavoriteTracks(_cachedFavoriteTracks.values.toList());
        }
      }
      storage.markCleanedLegacyFavorites();
    }

    // 4. 恢复历史记录
    final savedHistory = storage.getPlayHistory();
    if (savedHistory != null && savedHistory.isNotEmpty) {
      _playHistory.clear();
      _playHistory.addAll(savedHistory);
    }

    // 5. 恢复导入歌单
    final savedPlaylists = storage.getImportedPlaylists();
    if (savedPlaylists != null && savedPlaylists.isNotEmpty) {
      _importedPlaylists.clear();
      _importedPlaylists.addAll(savedPlaylists);
    }

    // 6. 恢复私人 FM 屏蔽曲目黑名单
    _loadBlockedTrackIds();

    // 7. 恢复最近播放队列快照（冷启保持暂停态，不自动抢占播放）
    if (restoreQueue) {
      _restoreQueueSnapshot();
    }
  }

  /// 从本地持久化重新载入（在多端云同步或离线快照合并后热刷新）
  void reloadFromStorage() {
    _loadFromStorage(restoreQueue: _playlist.isEmpty);
    if (_playlist.isNotEmpty) {
      _hydratePlaylistLyricsFromLocalLibrary();
    }
    notifyListeners();
  }

  void _initAudioListeners() {
    _positionSub = _backend.onPositionChanged.listen((p) {
      final guardUntil = _seekGuardUntil;
      if (guardUntil != null) {
        if (DateTime.now().isBefore(guardUntil)) {
          final target = _lastSeekTarget ?? Duration.zero;
          if ((p - target).inMilliseconds.abs() > 1500) {
            return;
          }
        } else {
          _seekGuardUntil = null;
          _lastSeekTarget = null;
        }
      }
      _position = p;
      final now = DateTime.now();
      final elapsed = now.difference(_lastPositionNotifyTime);
      final jumpedMs = (p - _lastNotifiedPosition).inMilliseconds.abs();
      if (p == Duration.zero || elapsed >= _positionNotifyThrottle || jumpedMs >= 900) {
        _lastPositionNotifyTime = now;
        _lastNotifiedPosition = p;
        if (!_isDisposed) {
          positionListenable.value = p;
        }
      }
      if (_isPlaying &&
          now.difference(_lastPositionPersistTime) >= const Duration(seconds: 5)) {
        _lastPositionPersistTime = now;
        unawaited(
          StorageService.instance.savePlaybackQueuePositionMs(p.inMilliseconds),
        );
      }
      _maybePreResolveNextTrack(p);
      _syncActiveLyricLine(p);
    });

    _durationSub = _backend.onDurationChanged.listen((d) {
      if (d > Duration.zero && d != _duration) {
        _duration = d;
        _syncNowPlayingMetadata(_isPlaying);
        notifyListeners();
        unawaited(maybeRecoverTruncatedPreview(d));
      }
    });

    _playingSub = _backend.onPlayingChanged.listen((playing) {
      // 仅当当前会话仍处于切歌/取流过渡态时，忽略旧音轨尾音释放引发的 playing=false；
      // 暂停状态下热切换音质期间同时屏蔽瞬态 playing=true 防 UI/通知栏闪烁
      if (_transitioningSessionId == _playSessionId &&
          (!playing || _preservePausedSessionId == _playSessionId)) {
        return;
      }
      if (_isPlaying != playing) {
        _isPlaying = playing;
        _syncNowPlayingMetadata(playing);
        notifyListeners();
      }
    });

    _completeSub = _backend.onPlayerComplete.listen((_) {
      _onTrackCompleted();
    });

    final backend = _backend;
    if (backend is NativeMediaEventBackend) {
      _mediaButtonSub = backend.onMediaButton.listen(_handleNativeMediaButton);
      _nativeSeekSub = backend.onSeekTo.listen(seek);
      _playbackErrorSub = backend.onPlaybackError.listen(_handleNativePlaybackError);
    }
  }

  void _handleNativeMediaButton(String rawAction) {
    if (_isDisposed) return;
    switch (rawAction.trim().toLowerCase()) {
      case 'play':
        play();
        break;
      case 'pause':
        pause();
        break;
      case 'toggleplay':
      case 'toggle_play':
      case 'playpause':
      case 'play_pause':
        togglePlay();
        break;
      case 'next':
      case 'skip_to_next':
        next();
        break;
      case 'previous':
      case 'prev':
      case 'skip_to_previous':
        previous();
        break;
      case 'stop':
        pause();
        seek(Duration.zero);
        break;
      case 'dismiss':
        _updateLoadingState(() {
          _playSessionId++;
          _transitioningSessionId = null;
        });
        if (_isPlaying) {
          _isPlaying = false;
          StorageService.instance.savePlaybackQueuePositionMs(_position.inMilliseconds);
          unawaited(_backend.pause());
          notifyListeners();
        }
        break;
      default:
        debugPrint('[AudioPlayerService] 忽略未识别原生媒体事件: $rawAction');
    }
  }

  void _handleNativePlaybackError(String message) {
    if (_isDisposed) return;
    debugPrint('[AudioPlayerService] 原生播放引擎报告错误: $message');
    if (_transitioningSessionId == null && _isPlaying) {
      final track = currentTrack;
      final isOnlineTrack = track != null &&
          (track.localPath == null || track.localPath!.isEmpty) &&
          track.source != 'test-fail';
      if (isOnlineTrack) {
        final excluded = _autoFailoverExcluded.putIfAbsent(
          track.id,
          () => <String>{},
        );
        if (excluded.length < 3) {
          final badSrc = track.source.trim().toLowerCase();
          if (badSrc.isNotEmpty) {
            excluded.add(badSrc);
          }
          OnlineMusicService.clearUrlCache();
          _setPlaybackNotice(
            '当前音源播放异常，正在自动切换其他可用音源…',
            autoDismissSeconds: isRunningInTest ? 0 : 3,
          );
          notifyListeners();
          unawaited(
            _executeRealPlay(
              track,
              initialExcludedSources: Set<String>.from(excluded),
            ),
          );
          return;
        }
      }
      _isPlaying = false;
      _setPlaybackNotice('音频播放异常: $message', autoDismissSeconds: 4);
      _syncNowPlayingMetadata(false);
      notifyListeners();
    }
  }

  /// 检测隐式“伪全曲、实为 30~45 秒截断试听片段”并自动拉黑当前源无缝切换完整音源
  @visibleForTesting
  Future<bool> maybeRecoverTruncatedPreview(Duration realDuration) async {
    if (_isDisposed ||
        !_isPlaying ||
        _isAutoRecoveringTruncated ||
        _transitioningSessionId != null) {
      return false;
    }
    final track = currentTrack;
    if (track == null) return false;
    if (track.localPath != null && track.localPath!.isNotEmpty) return false;
    if (track.isPreview) return false;

    final lowerSrc = track.source.trim().toLowerCase();
    if (lowerSrc.contains('itunes') ||
        lowerSrc.contains('preset') ||
        lowerSrc.contains('mellow') ||
        lowerSrc == 'test-fail') {
      return false;
    }

    // 仅当原曲元数据 >= 90s 且实测流时长落在 15s~48s（且不足原曲一半）时判定为截断试听
    if (track.duration < const Duration(seconds: 90)) return false;
    if (realDuration < const Duration(seconds: 15) ||
        realDuration > const Duration(seconds: 48)) {
      return false;
    }
    if (realDuration.inMilliseconds * 2 >= track.duration.inMilliseconds) {
      return false;
    }

    final excluded = _autoFailoverExcluded.putIfAbsent(
      track.id,
      () => <String>{},
    );
    if (excluded.length >= 2) return false;

    if (lowerSrc.isNotEmpty) {
      excluded.add(lowerSrc);
    }
    excluded.add('itunes-preview');

    final session = _playSessionId;
    _isAutoRecoveringTruncated = true;
    try {
      OnlineMusicService.clearUrlCache();
      final replacement = await _resolveStreamForPlay(
        track,
        forceRefresh: true,
        excludedSources: Set<String>.from(excluded),
      );
      if (_isDisposed || session != _playSessionId) return false;
      if (replacement == null ||
          replacement.url.isEmpty ||
          replacement.isPreview ||
          replacement.url == track.audioUrl) {
        return false;
      }

      final switched = await _playResolvedStream(track, replacement, session);
      if (switched && !_isDisposed && session == _playSessionId) {
        _setPlaybackNotice(
          '检测到 ${realDuration.inSeconds} 秒试听片段，已自动切换至「${formatSourceDisplayName(replacement.actualSource)}」完整版',
          autoDismissSeconds: isRunningInTest ? 0 : 4,
        );
        notifyListeners();
        return true;
      }
      return false;
    } catch (e) {
      debugPrint('[AudioPlayerService] 截断试听自动换源失败: $e');
      return false;
    } finally {
      _isAutoRecoveringTruncated = false;
    }
  }

  void _onTrackCompleted() {
    if (_pauseAfterCurrent) {
      pause();
      cancelSleepTimer();
      return;
    }
    if (_mode == PlaybackMode.singleLoop) {
      unawaited(_replayCurrentTrackFromStart());
    } else {
      next();
    }
  }

  /// 单曲循环自然播完后原子串行重播，确保底层状态先归零再恢复
  Future<void> _replayCurrentTrackFromStart() async {
    if (_isDisposed || currentTrack == null) return;
    final session = ++_playSessionId;
    _isPlaying = true;
    _position = Duration.zero;
    positionListenable.value = Duration.zero;
    _pendingRestorePosition = null;
    _syncActiveLyricLine(Duration.zero);
    StorageService.instance.savePlaybackQueuePositionMs(0);
    _syncNowPlayingMetadata(true);
    notifyListeners();

    try {
      await _backend.seek(Duration.zero);
      if (_isDisposed || session != _playSessionId) return;
      await _backend.resume();
    } catch (e) {
      debugPrint('[AudioPlayerService] 单曲循环重播失败，尝试重新拉流播放: $e');
      if (!_isDisposed && session == _playSessionId) {
        final track = currentTrack;
        if (track != null) {
          unawaited(_executeRealPlay(track));
        }
      }
    }
  }

  // 导入外部歌单（与当前待播队列解耦，不再强行向 _playlist 塞歌）
  void addImportedPlaylist(ImportedPlaylist playlist) {
    _importedPlaylists.removeWhere((p) => p.id == playlist.id);
    _importedPlaylists.insert(0, playlist);
    StorageService.instance.saveImportedPlaylists(_importedPlaylists);
    notifyListeners();
  }

  /// 创建自建歌单
  ImportedPlaylist createCustomPlaylist(
    String title, {
    String? description,
    String? coverUrl,
    List<Track>? initialTracks,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final tracks = List<Track>.from(initialTracks ?? []);
    final defaultCover = tracks.isNotEmpty
        ? tracks.first.coverUrl
        : 'https://p2.music.126.net/L3cE6x8y2g6n7Q0o4w0z_g==/109951165123987114.jpg';

    final pl = ImportedPlaylist(
      id: 'custom-$now',
      title: title.trim().isEmpty ? '我的自建歌单' : title.trim(),
      coverUrl: (coverUrl != null && coverUrl.isNotEmpty) ? coverUrl : defaultCover,
      description: description ?? '自建个性化歌单',
      trackCount: tracks.length,
      tracks: tracks,
      isCustom: true,
      createdAt: now,
    );

    _importedPlaylists.insert(0, pl);
    StorageService.instance.saveImportedPlaylists(_importedPlaylists);
    notifyListeners();
    return pl;
  }

  /// 删除歌单 (自建或已导入)
  bool deletePlaylist(String playlistId) {
    final prevLen = _importedPlaylists.length;
    _importedPlaylists.removeWhere((p) => p.id == playlistId);
    if (_importedPlaylists.length != prevLen) {
      StorageService.instance.saveImportedPlaylists(_importedPlaylists);
      notifyListeners();
      return true;
    }
    return false;
  }

  /// 重命名与编辑歌单
  bool renamePlaylist(String playlistId, String newTitle, [String? newDescription]) {
    final idx = _importedPlaylists.indexWhere((p) => p.id == playlistId);
    if (idx != -1) {
      final old = _importedPlaylists[idx];
      _importedPlaylists[idx] = old.copyWith(
        title: newTitle.trim().isEmpty ? old.title : newTitle.trim(),
        description: newDescription ?? old.description,
      );
      StorageService.instance.saveImportedPlaylists(_importedPlaylists);
      notifyListeners();
      return true;
    }
    return false;
  }

  /// 将曲目添加到指定歌单 (若已存在则返回 false，未存在则加入并返回 true；与待播队列解耦)
  bool addTrackToPlaylist(String playlistId, Track track) {
    final idx = _importedPlaylists.indexWhere((p) => p.id == playlistId);
    if (idx != -1) {
      final old = _importedPlaylists[idx];
      if (old.tracks.any((t) => t.id == track.id)) {
        return false; // 已收录
      }
      final newTracks = List<Track>.from(old.tracks)..add(track);
      _importedPlaylists[idx] = old.copyWith(
        tracks: newTracks,
        trackCount: newTracks.length,
        coverUrl: (old.tracks.isEmpty && track.coverUrl.isNotEmpty) ? track.coverUrl : old.coverUrl,
      );
      StorageService.instance.saveImportedPlaylists(_importedPlaylists);
      notifyListeners();
      return true;
    }
    return false;
  }

  /// 从指定歌单中移除曲目
  bool removeTrackFromPlaylist(String playlistId, String trackId) {
    final idx = _importedPlaylists.indexWhere((p) => p.id == playlistId);
    if (idx != -1) {
      final old = _importedPlaylists[idx];
      final newTracks = old.tracks.where((t) => t.id != trackId).toList();
      _importedPlaylists[idx] = old.copyWith(
        tracks: newTracks,
        trackCount: newTracks.length,
      );
      StorageService.instance.saveImportedPlaylists(_importedPlaylists);
      notifyListeners();
      return true;
    }
    return false;
  }

  /// 检查某首歌曲是否已收录在指定歌单中
  bool isTrackInPlaylist(String playlistId, String trackId) {
    final pl = _importedPlaylists.where((p) => p.id == playlistId).firstOrNull;
    if (pl == null) return false;
    return pl.tracks.any((t) => t.id == trackId);
  }

  /// 一键将我喜欢的音乐批量导出为自建歌单
  ImportedPlaylist? exportFavoritesToPlaylist(String playlistTitle) {
    final favs = favoriteTracks;
    return createCustomPlaylist(
      playlistTitle.trim().isEmpty ? '我的心动精选歌单' : playlistTitle.trim(),
      description: '由「我喜欢的音乐」心动收藏一键导出 · 共 ${favs.length} 首',
      initialTracks: favs,
    );
  }

  // 一键替换为新歌单并播放
  void playPlaylist(List<Track> tracks, {int startIndex = 0}) {
    if (tracks.isEmpty) return;
    _playlist
      ..clear()
      ..addAll(tracks);
    var targetIndex = startIndex.clamp(0, _playlist.length - 1);
    if (_blockedTrackIds.contains(_playlist[targetIndex].id)) {
      final unblocked = _findNextUnblockedIndex(startFrom: targetIndex, step: 1);
      if (unblocked != null) {
        targetIndex = unblocked;
      }
    }
    _currentIndex = targetIndex;
    _pendingRestorePosition = null;
    _preResolvedTrackKey = null;
    if (_mode == PlaybackMode.shuffle) {
      _rebuildShuffleOrder(anchorIndex: targetIndex);
    } else {
      _shuffledOrder = [];
      _shuffleCursor = -1;
    }
    _startTrackAtCurrentIndex();
  }

  // 追加多首歌曲到当前待播列表
  void appendPlaylist(List<Track> tracks) {
    if (tracks.isEmpty) return;
    final prevLen = _playlist.length;
    _playlist.addAll(tracks);
    if (_mode == PlaybackMode.shuffle) {
      if (_shuffledOrder.isEmpty) {
        _rebuildShuffleOrder(anchorIndex: _currentIndex);
      } else {
        final rng = Random();
        for (int idx = prevLen; idx < _playlist.length; idx++) {
          if (!_blockedTrackIds.contains(_playlist[idx].id)) {
            final insertStart = (_shuffleCursor + 1).clamp(0, _shuffledOrder.length);
            final insertPos =
                insertStart + rng.nextInt(_shuffledOrder.length - insertStart + 1);
            _shuffledOrder.insert(insertPos, idx);
          }
        }
      }
    }
    _preResolvedTrackKey = null;
    _persistQueueSnapshot();
    notifyListeners();
  }

  void _loadLyricIfNeed(Track track, {bool force = false}) {
    unawaited(_loadLyricAsync(track, force: force));
  }

  /// 强制重新拉取当前播放曲目歌词（跳过歌词内存缓存）
  Future<void> reloadCurrentTrackLyrics() async {
    if (_isDisposed) return;
    final track = currentTrack;
    if (track == null) return;
    await _loadLyricAsync(track, force: true, forceRefreshCache: true);
  }

  Future<void> _loadLyricAsync(
    Track track, {
    bool force = false,
    bool forceRefreshCache = false,
  }) async {
    if (_isDisposed) return;
    // 若歌词为空、或强制刷新、或当前歌词行数过少 (<= 10 行疑似预设 Mock 短词)、或包含假词/旧版本地占位词特征，无条件重新加载歌词
    final hasMockSignature = track.lyrics.any((l) =>
        l.text.contains('Mellow 官方声学工坊') ||
        l.text.contains('Modern Soft Sound Studio') ||
        l.text.contains('清风拂过绿水波澜起伏'));
    final hasPlaceholderLyrics =
        LocalMusicService.hasLegacyPlaceholderLyrics(track.lyrics);
    final shouldFetch = force ||
        track.lyrics.isEmpty ||
        hasMockSignature ||
        hasPlaceholderLyrics ||
        (!isRunningInTest && track.lyrics.length <= 10);
    if (!shouldFetch) {
      if (_isLoadingLyrics && _loadingLyricsTrackId != track.id) {
        _lyricRequestGeneration++;
        _setLyricsLoading(false);
      }
      return;
    }

    final session = _playSessionId;
    final cancelToken = _activeResolveCancelToken;
    final reqGen = ++_lyricRequestGeneration;
    _setLyricsLoading(true, trackId: track.id);

    try {
      final hasLocalPath =
          track.localPath != null && track.localPath!.isNotEmpty;
      final hasNoEffectiveLyrics =
          track.lyrics.isEmpty || hasPlaceholderLyrics;
      if (hasLocalPath && hasNoEffectiveLyrics) {
        final localLyrics = await LocalMusicService.instance
            .extractLocalLyricsFromFile(File(track.localPath!));
        if (_isDisposed || session != _playSessionId) return;
        if (localLyrics.isNotEmpty) {
          final unmodifiableLocal = List<LyricLine>.unmodifiable(localLyrics);
          final idx = _playlist.indexWhere((t) => t.id == track.id);
          if (idx != -1) {
            _playlist[idx] =
                _playlist[idx].copyWith(lyrics: unmodifiableLocal);
            if (currentTrack?.id == track.id) {
              _syncActiveLyricLine(_position, force: true);
            }
          }
          unawaited(
            LocalMusicService.instance.updateTrackLyrics(
              track.id,
              unmodifiableLocal,
            ),
          );
          _persistQueueSnapshot();
          if (reqGen == _lyricRequestGeneration) {
            _isLoadingLyrics = false;
            _loadingLyricsTrackId = null;
          }
          notifyListeners();
          return;
        }
      }

      final effectiveArtist =
          LocalMusicService.isPlaceholderArtist(track.artist)
              ? ''
              : track.artist;
      final effectiveDuration =
          (currentTrack?.id == track.id && duration > Duration.zero)
              ? duration
              : track.duration;
      final lyrics = await OnlineMusicService.fetchTrackLyric(
        track.id,
        title: track.title,
        artist: effectiveArtist,
        expectedDuration: effectiveDuration,
        cancelToken: cancelToken,
        forceRefresh: forceRefreshCache,
      );
      if (_isDisposed || session != _playSessionId) return;

      final idx = _playlist.indexWhere((t) => t.id == track.id);
      final currentLyrics = idx != -1 ? _playlist[idx].lyrics : track.lyrics;
      final currentHasPlaceholder =
          LocalMusicService.hasLegacyPlaceholderLyrics(currentLyrics);
      final canOverwriteWithFetched = lyrics.isNotEmpty &&
          (lyrics.length > currentLyrics.length ||
              forceRefreshCache ||
              hasMockSignature ||
              hasPlaceholderLyrics ||
              currentHasPlaceholder ||
              (force && currentLyrics.length <= 10));
      if (canOverwriteWithFetched && idx != -1) {
        final unmodifiableOnline = List<LyricLine>.unmodifiable(lyrics);
        _playlist[idx] = _playlist[idx].copyWith(lyrics: unmodifiableOnline);
        if (currentTrack?.id == track.id) {
          _syncActiveLyricLine(_position, force: true);
        }
        if (track.id.startsWith('local_') || hasLocalPath) {
          unawaited(
            LocalMusicService.instance.updateTrackLyrics(
              track.id,
              unmodifiableOnline,
            ),
          );
        }
        _persistQueueSnapshot();
      }
      if (reqGen == _lyricRequestGeneration) {
        _isLoadingLyrics = false;
        _loadingLyricsTrackId = null;
      }
      notifyListeners();
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.cancel) return;
      debugPrint('[AudioPlayerService] 异步拉取歌词异常: $e');
    } finally {
      if (!_isDisposed &&
          reqGen == _lyricRequestGeneration &&
          _isLoadingLyrics) {
        _setLyricsLoading(false);
      }
    }
  }

  CancelToken _resetActiveResolveCancelToken([String reason = '切歌或会话变更']) {
    _cancelActiveResolve(reason);
    final token = CancelToken();
    _activeResolveCancelToken = token;
    return token;
  }

  void _cancelActiveResolve([String reason = '切歌或会话变更']) {
    final prev = _activeResolveCancelToken;
    _activeResolveCancelToken = null;
    if (prev != null && !prev.isCancelled) {
      prev.cancel(reason);
    }
  }

  void _syncNowPlayingMetadata(bool isPlaying, {Track? overrideTrack}) {
    if (_isDisposed) return;
    final target = overrideTrack ?? currentTrack;
    if (target == null) {
      WindowsSmtcService.instance.clear();
      unawaited(_backend.clearNowPlaying());
      return;
    }
    final dur = duration;
    WindowsSmtcService.instance.updateMetadata(target);
    WindowsSmtcService.instance.updatePlaybackState(isPlaying);
    WindowsSmtcService.instance.updateTimeline(_position, dur);
    unawaited(_backend.updateNowPlayingMetadata(
      trackId: target.id,
      title: target.title,
      artist: target.artist,
      album: target.album,
      coverUrl: target.coverUrl,
      durationMs: dur.inMilliseconds,
      positionMs: _position.inMilliseconds,
      isPlaying: isPlaying,
    ));
  }

  void _syncActiveLyricLine(Duration pos, {bool force = false}) {
    if (_isDisposed) return;
    final target = currentTrack;
    final lockscreenEnabled =
        DesktopFloatingLyricService.instance.lockscreenLyricEnabled;

    if (target == null || target.lyrics.isEmpty) {
      if (force || _activeLyricTrackId != target?.id || _activeLyricIndex != -1) {
        _activeLyricTrackId = target?.id;
        _activeLyricIndex = -1;
        currentLyricLineListenable.value = '';
        unawaited(_backend.updateLyricLine(''));
        unawaited(WindowsSmtcService.instance.updateLyricLine(
          '',
          nextLine: '',
          lockscreenEnabled: lockscreenEnabled,
          track: target,
        ));
        DesktopFloatingLyricService.instance.updateLyric(
          currentLine: '',
          nextLine: '',
          track: target,
        );
      }
      return;
    }

    int hitIndex = -1;
    for (int i = target.lyrics.length - 1; i >= 0; i--) {
      if (pos >= target.lyrics[i].time) {
        hitIndex = i;
        break;
      }
    }

    if (!force && _activeLyricTrackId == target.id && _activeLyricIndex == hitIndex) {
      return;
    }

    _activeLyricTrackId = target.id;
    _activeLyricIndex = hitIndex;
    final currentLine = hitIndex >= 0 ? target.lyrics[hitIndex].text : '';
    final nextIdx = hitIndex + 1;
    final nextLine =
        (nextIdx >= 0 && nextIdx < target.lyrics.length) ? target.lyrics[nextIdx].text : '';

    currentLyricLineListenable.value = currentLine;
    final pushedLockscreenLine = lockscreenEnabled ? currentLine : '';
    final pushedLockscreenNext = lockscreenEnabled ? nextLine : '';
    unawaited(_backend.updateLyricLine(pushedLockscreenLine));
    unawaited(WindowsSmtcService.instance.updateLyricLine(
      pushedLockscreenLine,
      nextLine: pushedLockscreenNext,
      lockscreenEnabled: lockscreenEnabled,
      track: target,
    ));
    DesktopFloatingLyricService.instance.updateLyric(
      currentLine: currentLine,
      nextLine: nextLine,
      track: target,
    );
  }

  void _startTrackAtCurrentIndex() {
    if (_isDisposed || _playlist.isEmpty) return;
    _currentIndex = _currentIndex.clamp(0, _playlist.length - 1);
    final target = _playlist[_currentIndex];
    _pendingRestorePosition = null;
    _preResolvedTrackKey = null;
    if (_mode == PlaybackMode.shuffle) {
      final posInShuffle = _shuffledOrder.indexOf(_currentIndex);
      if (posInShuffle != -1) {
        _shuffleCursor = posInShuffle;
      } else {
        _rebuildShuffleOrder(anchorIndex: _currentIndex);
      }
    }
    _seekGuardUntil = null;
    _lastSeekTarget = null;
    _position = Duration.zero;
    _duration = target.duration;
    _lastNotifiedPosition = Duration.zero;
    positionListenable.value = Duration.zero;
    _currentLoadedTrackId = null;
    _recordHistory(target);
    _isPlaying = true;
    WindowsTrayService.instance.updateTooltip(target);
    _syncActiveLyricLine(Duration.zero, force: true);
    _syncNowPlayingMetadata(true, overrideTrack: target);
    _persistQueueSnapshot();
    unawaited(_executeRealPlay(target));
    notifyListeners();
    _loadLyricIfNeed(target);
  }

  // 核心播放控制
  void togglePlay() {
    if (_isPlaying) {
      pause();
    } else {
      play();
    }
  }

  void _maybeRequestAndroidNotificationPermissionOnce() {
    if (_notifPermPromptScheduled ||
        kIsWeb ||
        isRunningInTest ||
        !Platform.isAndroid) {
      return;
    }
    try {
      if (StorageService.instance.hasPromptedNotificationPermission()) {
        _notifPermPromptScheduled = true;
        return;
      }
      _notifPermPromptScheduled = true;
      unawaited(StorageService.instance.markPromptedNotificationPermission());
      unawaited(
        _androidAudioChannel
            .invokeMethod<dynamic>('requestNotificationPermission')
            .catchError((Object _) => null),
      );
    } catch (_) {}
  }

  void play() {
    if (_playlist.isEmpty) return;
    final track = currentTrack;
    if (track == null) return;
    _maybeRequestAndroidNotificationPermissionOnce();

    // 若当前音源已在声卡中装载就绪且处于暂停态，直接恢复播放，保持当前进度
    if (!_isPlaying && _currentLoadedTrackId == track.id) {
      _isPlaying = true;
      final restorePos = _consumePendingRestorePosition();
      Future<void> resumeFuture;
      if (restorePos != null && restorePos > Duration.zero) {
        _position = restorePos;
        _lastNotifiedPosition = restorePos;
        positionListenable.value = restorePos;
        _syncActiveLyricLine(restorePos, force: true);
        resumeFuture = _backend.seek(restorePos).then((_) => _backend.resume());
      } else {
        resumeFuture = _backend.resume();
      }
      resumeFuture.catchError((e) {
        debugPrint('[AudioPlayerService] 恢复播放异常，自动重新加载: $e');
        _executeRealPlay(track);
      });
      _syncAudioEffectsToBackend();
      _syncNowPlayingMetadata(true, overrideTrack: track);
      notifyListeners();
      return;
    }

    _isPlaying = true;
    WindowsTrayService.instance.updateTooltip(track);
    _syncNowPlayingMetadata(true, overrideTrack: track);
    unawaited(_executeRealPlay(track));
    _loadLyricIfNeed(track);
    notifyListeners();
  }

  void pause() {
    _updateLoadingState(() {
      _playSessionId++;
      _transitioningSessionId = null;
    });
    _lyricRequestGeneration++;
    _isLoadingLyrics = false;
    _loadingLyricsTrackId = null;
    _cancelActiveResolve('用户暂停播放');
    _autoSkipTimer?.cancel();
    _isPlaying = false;
    unawaited(
      StorageService.instance.savePlaybackQueuePositionMs(_position.inMilliseconds),
    );
    unawaited(_backend.pause());
    _syncNowPlayingMetadata(false);
    notifyListeners();
  }

  void playTrack(Track track) {
    final isSameTrack = currentTrack?.id == track.id;
    final index = _playlist.indexWhere((t) => t.id == track.id);
    if (index != -1) {
      _currentIndex = index;
      if (_mode == PlaybackMode.shuffle) {
        final pos = _shuffledOrder.indexOf(index);
        if (pos != -1) {
          _shuffleCursor = pos;
        } else {
          _rebuildShuffleOrder(anchorIndex: index);
        }
      }
    } else {
      _playlist.insert(0, track);
      _currentIndex = 0;
      if (_mode == PlaybackMode.shuffle) {
        if (_shuffledOrder.isEmpty) {
          _rebuildShuffleOrder(anchorIndex: 0);
        } else {
          for (int i = 0; i < _shuffledOrder.length; i++) {
            _shuffledOrder[i]++;
          }
          if (!_blockedTrackIds.contains(track.id)) {
            final insertPos = (_shuffleCursor + 1).clamp(0, _shuffledOrder.length);
            _shuffledOrder.insert(insertPos, 0);
            _shuffleCursor = insertPos;
          }
        }
      }
    }

    // 若点击的正是当前暂停曲目，无缝恢复播放
    if (isSameTrack && !_isPlaying && _currentLoadedTrackId == track.id) {
      play();
      return;
    }

    _startTrackAtCurrentIndex();
  }

  static AudioQuality _inferQualityFromUrl(String url) {
    return OnlineMusicService.inferQualityFromUrl(
      url,
      fallback: LxSourceEngine.instance.preferredQuality,
    );
  }

  Duration? _consumePendingRestorePosition() {
    final pos = _pendingRestorePosition;
    _pendingRestorePosition = null;
    return pos;
  }

  void _maybePreResolveNextTrack(Duration pos) {
    if (_isDisposed || !_isPlaying || isRunningInTest || _playlist.length <= 1) {
      return;
    }
    final dur = duration;
    if (dur < const Duration(seconds: 35)) return;
    if (dur - pos > const Duration(seconds: 20)) return;

    final nextIdx = _peekNextIndex();
    if (nextIdx == null || nextIdx == _currentIndex) return;
    final nextTrack = _playlist[nextIdx];
    final engine = LxSourceEngine.instance;
    final key =
        '${currentTrack?.id ?? ''}->${nextTrack.id}:${nextTrack.source}:${engine.activeSourceId}:${engine.preferredQuality.value}';
    if (_preResolvedTrackKey == key) return;
    _preResolvedTrackKey = key;

    final prevToken = _preResolveCancelToken;
    if (prevToken != null && !prevToken.isCancelled) {
      prevToken.cancel('更新下一首后台预解析目标');
    }
    final token = CancelToken();
    _preResolveCancelToken = token;

    unawaited(() async {
      try {
        if (nextTrack.localPath == null || nextTrack.localPath!.isEmpty) {
          await OnlineMusicService.resolveAudioStream(
            nextTrack,
            cancelToken: token,
          );
        }
        if (_isDisposed || token.isCancelled) return;
        if (nextTrack.lyrics.isEmpty ||
            LocalMusicService.hasLegacyPlaceholderLyrics(nextTrack.lyrics)) {
          List<LyricLine> lyrics = const [];
          final hasNextLocalPath =
              nextTrack.localPath != null && nextTrack.localPath!.isNotEmpty;
          if (hasNextLocalPath) {
            lyrics = await LocalMusicService.instance
                .extractLocalLyricsFromFile(File(nextTrack.localPath!));
            if (_isDisposed || token.isCancelled) return;
          }
          if (lyrics.isEmpty) {
            final nextArtist =
                LocalMusicService.isPlaceholderArtist(nextTrack.artist)
                    ? ''
                    : nextTrack.artist;
            lyrics = await OnlineMusicService.fetchTrackLyric(
              nextTrack.id,
              title: nextTrack.title,
              artist: nextArtist,
              expectedDuration: nextTrack.duration,
              cancelToken: token,
            );
            if (_isDisposed || token.isCancelled) return;
          }
          if (lyrics.isNotEmpty) {
            final unmodifiableLyrics = List<LyricLine>.unmodifiable(lyrics);
            final idx = _playlist.indexWhere((t) => t.id == nextTrack.id);
            if (idx != -1 &&
                (_playlist[idx].lyrics.isEmpty ||
                    LocalMusicService.hasLegacyPlaceholderLyrics(
                        _playlist[idx].lyrics))) {
              _playlist[idx] =
                  _playlist[idx].copyWith(lyrics: unmodifiableLyrics);
              if (nextTrack.id.startsWith('local_') || hasNextLocalPath) {
                unawaited(
                  LocalMusicService.instance.updateTrackLyrics(
                    nextTrack.id,
                    unmodifiableLyrics,
                  ),
                );
              }
              _persistQueueSnapshot();
            }
          }
        }
      } catch (_) {}
    }());
  }

  Future<bool> _playResolvedStream(
    Track track,
    ResolvedAudioStream stream,
    int session,
  ) async {
    final safeUrl = OnlineMusicService.upgradeToSecureUrl(stream.url);
    final isItunesPreview = stream.isPreview ||
        safeUrl.contains('mzstatic.com') ||
        safeUrl.contains('apple.com');
    final activeSource = stream.actualSource.isNotEmpty
        ? stream.actualSource
        : _inferSourceFromUrl(safeUrl, track.source);
    final isResolvedFullSource = !isItunesPreview &&
        !stream.isPreview &&
        !safeUrl.startsWith('memory://');
    final idx = _playlist.indexWhere((t) => t.id == track.id);
    final existingLyrics = idx != -1 ? _playlist[idx].lyrics : const <LyricLine>[];
    final latestLyrics =
        existingLyrics.isNotEmpty ? existingLyrics : track.lyrics;
    final activeTrack = track.copyWith(
      audioUrl: safeUrl,
      source: activeSource,
      isPreview: isResolvedFullSource ? false : (isItunesPreview || track.isPreview),
      lyrics: latestLyrics,
    );
    _actualQuality = stream.actualQuality;

    if (idx != -1) {
      _playlist[idx] = activeTrack;
    }

    await _backend.play(safeUrl, headers: stream.headers);
    if (_isDisposed || session != _playSessionId) return false;

    final restorePos = _consumePendingRestorePosition();
    if (restorePos != null && restorePos > Duration.zero) {
      final cappedPos =
          (isItunesPreview && restorePos >= const Duration(seconds: 30))
              ? Duration.zero
              : restorePos;
      if (cappedPos > Duration.zero) {
        await _backend.seek(cappedPos);
        if (_isDisposed || session != _playSessionId) return false;
        _position = cappedPos;
        _lastNotifiedPosition = cappedPos;
        positionListenable.value = cappedPos;
      }
    }

    await _backend.resume().catchError((e) {
      debugPrint('[AudioPlayerService] 唤醒 resume 忽略异常: $e');
    });
    if (_isDisposed || session != _playSessionId) return false;

    _updateLoadingState(() {
      _isPlaying = true;
      _transitioningSessionId = null;
      _currentLoadedTrackId = track.id;
      _consecutiveFailures = 0;
    });

    await _backend.setVolume(volume);
    if (_isDisposed || session != _playSessionId) return false;

    _syncAudioEffectsToBackend();
    _syncActiveLyricLine(_position, force: true);
    _syncNowPlayingMetadata(true, overrideTrack: activeTrack);
    WindowsTrayService.instance.updateTooltip(activeTrack);
    _persistQueueSnapshot();
    notifyListeners();
    return true;
  }

  static const int _localHeaderProbeBytes = 8192;

  static AudioQuality _fallbackLocalQualityByExtension(String rawPath) {
    final lower = rawPath.toLowerCase();
    if (lower.endsWith('.flac') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.aiff') ||
        lower.endsWith('.aif') ||
        lower.endsWith('.alac') ||
        lower.endsWith('.ape') ||
        lower.endsWith('.dsf') ||
        lower.endsWith('.dff')) {
      return AudioQuality.flac;
    }
    return AudioQuality.k320k;
  }

  /// 读取真实本地音频文件头少量字节探测实际声学规格（位深/采样率/比特率），失败时回退扩展名
  static Future<AudioQuality> _detectLocalAudioQuality(String rawPath) async {
    final fallback = _fallbackLocalQualityByExtension(rawPath);
    if (kIsWeb ||
        rawPath.startsWith('content://') ||
        rawPath.startsWith('asset:') ||
        rawPath.startsWith('http://') ||
        rawPath.startsWith('https://')) {
      return fallback;
    }

    RandomAccessFile? raf;
    try {
      final file = File(rawPath);
      if (!file.existsSync()) return fallback;
      final fileLen = await file.length();
      if (fileLen < 12) return fallback;

      raf = await file.open(mode: FileMode.read);
      final headLen =
          fileLen < _localHeaderProbeBytes ? fileLen : _localHeaderProbeBytes;
      final bytes = await raf.read(headLen);
      if (bytes.length < 12) return fallback;

      // 若头部包含 ID3v2 标签，计算标签末端偏移直达音频帧/容器头
      int audioOffset = 0;
      List<int> probeBytes = bytes;
      if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) {
        final tagSize = ((bytes[6] & 0x7F) << 21) |
            ((bytes[7] & 0x7F) << 14) |
            ((bytes[8] & 0x7F) << 7) |
            (bytes[9] & 0x7F);
        final footer = (bytes[5] & 0x10) != 0 ? 10 : 0;
        final targetOffset = 10 + tagSize + footer;
        if (targetOffset > 0 && targetOffset < fileLen) {
          if (targetOffset + 16 <= bytes.length) {
            audioOffset = targetOffset;
          } else if (targetOffset <= 32 * 1024 * 1024) {
            await raf.setPosition(targetOffset);
            final remaining = fileLen - targetOffset;
            final nextLen = remaining < _localHeaderProbeBytes
                ? remaining
                : _localHeaderProbeBytes;
            final afterId3 = await raf.read(nextLen);
            if (afterId3.length >= 4) {
              probeBytes = afterId3;
              audioOffset = 0;
            }
          }
        }
      }

      return _detectAudioHeaderQuality(
            probeBytes,
            audioOffset,
            rawPath: rawPath,
          ) ??
          fallback;
    } catch (_) {
      return fallback;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  static AudioQuality? _detectAudioHeaderQuality(
    List<int> bytes,
    int offset, {
    required String rawPath,
  }) {
    if (offset < 0 || offset + 4 > bytes.length) return null;

    if (bytes[offset] == 0x66 &&
        bytes[offset + 1] == 0x4C &&
        bytes[offset + 2] == 0x61 &&
        bytes[offset + 3] == 0x43) {
      return _detectFlacQuality(bytes, offset);
    }

    if (offset + 12 <= bytes.length &&
        bytes[offset] == 0x52 &&
        bytes[offset + 1] == 0x49 &&
        bytes[offset + 2] == 0x46 &&
        bytes[offset + 3] == 0x46 &&
        bytes[offset + 8] == 0x57 &&
        bytes[offset + 9] == 0x41 &&
        bytes[offset + 10] == 0x56 &&
        bytes[offset + 11] == 0x45) {
      return _detectWavQuality(bytes, offset);
    }

    if (offset + 8 <= bytes.length &&
        bytes[offset + 4] == 0x66 &&
        bytes[offset + 5] == 0x74 &&
        bytes[offset + 6] == 0x79 &&
        bytes[offset + 7] == 0x70) {
      return _detectM4aQuality(bytes, offset);
    }

    final lower = rawPath.toLowerCase();
    final isLosslessExt = lower.endsWith('.flac') ||
        lower.endsWith('.wav') ||
        lower.endsWith('.aiff') ||
        lower.endsWith('.aif') ||
        lower.endsWith('.alac') ||
        lower.endsWith('.ape') ||
        lower.endsWith('.dsf') ||
        lower.endsWith('.dff');
    if (!isLosslessExt) {
      return _detectMp3Quality(bytes, offset);
    }
    return null;
  }

  static AudioQuality _detectFlacQuality(List<int> bytes, int offset) {
    if (offset + 22 <= bytes.length && (bytes[offset + 4] & 0x7F) == 0) {
      final sampleRate = (bytes[offset + 18] << 12) |
          (bytes[offset + 19] << 4) |
          ((bytes[offset + 20] & 0xF0) >> 4);
      final bitsPerSample = (((bytes[offset + 20] & 0x01) << 4) |
              ((bytes[offset + 21] & 0xF0) >> 4)) +
          1;
      if (sampleRate > 0 && (bitsPerSample >= 24 || sampleRate > 48000)) {
        return AudioQuality.flac24bit;
      }
    }
    return AudioQuality.flac;
  }

  static AudioQuality? _detectWavQuality(List<int> bytes, int offset) {
    int pos = offset + 12;
    int chunks = 0;
    while (pos + 8 <= bytes.length && chunks < 32) {
      chunks++;
      final chunkSize = bytes[pos + 4] |
          (bytes[pos + 5] << 8) |
          (bytes[pos + 6] << 16) |
          (bytes[pos + 7] << 24);
      final isFmt = bytes[pos] == 0x66 &&
          bytes[pos + 1] == 0x6D &&
          bytes[pos + 2] == 0x74 &&
          bytes[pos + 3] == 0x20;
      if (isFmt && pos + 24 <= bytes.length) {
        final audioFormat = bytes[pos + 8] | (bytes[pos + 9] << 8);
        final sampleRate = bytes[pos + 12] |
            (bytes[pos + 13] << 8) |
            (bytes[pos + 14] << 16) |
            (bytes[pos + 15] << 24);
        int effectiveBits = bytes[pos + 22] | (bytes[pos + 23] << 8);
        if (audioFormat == 0xFFFE &&
            chunkSize >= 40 &&
            pos + 28 <= bytes.length) {
          final validBits = bytes[pos + 26] | (bytes[pos + 27] << 8);
          if (validBits > 0) {
            effectiveBits = validBits;
          }
        }
        return (effectiveBits >= 24 || sampleRate > 48000)
            ? AudioQuality.flac24bit
            : AudioQuality.flac;
      }
      final step = 8 + chunkSize + (chunkSize.isOdd ? 1 : 0);
      if (chunkSize < 0 ||
          chunkSize > bytes.length ||
          step <= 8 ||
          pos + step > bytes.length) {
        break;
      }
      pos += step;
    }
    return AudioQuality.flac;
  }

  static AudioQuality? _detectM4aQuality(List<int> bytes, int offset) {
    bool hasMp4a = false;
    for (int i = offset; i + 4 <= bytes.length; i++) {
      final b0 = bytes[i];
      if (b0 == 0x61 &&
          bytes[i + 1] == 0x6C &&
          bytes[i + 2] == 0x61 &&
          bytes[i + 3] == 0x63) {
        return AudioQuality.flac;
      }
      if (b0 == 0x6D &&
          bytes[i + 1] == 0x70 &&
          bytes[i + 2] == 0x34 &&
          bytes[i + 3] == 0x61) {
        hasMp4a = true;
      }
    }
    return hasMp4a ? AudioQuality.k320k : null;
  }

  static ({
    int bitrateKbps,
    int sampleRate,
    int samplesPerFrame,
    int frameLen,
    int versionBits,
    int channelMode,
  })? _parseMpegFrameHeader(List<int> bytes, int pos) {
    if (pos < 0 || pos + 4 > bytes.length) return null;
    final b0 = bytes[pos];
    final b1 = bytes[pos + 1];
    if (b0 != 0xFF || (b1 & 0xE0) != 0xE0) return null;

    final versionBits = (b1 >> 3) & 0x03;
    final layerBits = (b1 >> 1) & 0x03;
    if (versionBits == 1 || layerBits == 0) return null;

    final b2 = bytes[pos + 2];
    final bitrateIdx = (b2 >> 4) & 0x0F;
    final sampleRateIdx = (b2 >> 2) & 0x03;
    if (bitrateIdx == 0 || bitrateIdx == 15 || sampleRateIdx == 3) return null;

    final padding = (b2 >> 1) & 0x01;
    final channelMode = (bytes[pos + 3] >> 6) & 0x03;

    const mpeg1Rates = <int>[44100, 48000, 32000];
    const mpeg2Rates = <int>[22050, 24000, 16000];
    const mpeg25Rates = <int>[11025, 12000, 8000];
    final sampleRate = versionBits == 3
        ? mpeg1Rates[sampleRateIdx]
        : (versionBits == 2
            ? mpeg2Rates[sampleRateIdx]
            : mpeg25Rates[sampleRateIdx]);

    const mpeg1L1 = <int>[
      0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0,
    ];
    const mpeg1L2 = <int>[
      0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0,
    ];
    const mpeg1L3 = <int>[
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
    ];
    const mpeg2L1 = <int>[
      0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0,
    ];
    const mpeg2L23 = <int>[
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
    ];

    final int bitrateKbps;
    if (versionBits == 3) {
      bitrateKbps = layerBits == 3
          ? mpeg1L1[bitrateIdx]
          : (layerBits == 2 ? mpeg1L2[bitrateIdx] : mpeg1L3[bitrateIdx]);
    } else {
      bitrateKbps =
          layerBits == 3 ? mpeg2L1[bitrateIdx] : mpeg2L23[bitrateIdx];
    }
    if (bitrateKbps <= 0) return null;

    final int samplesPerFrame =
        layerBits == 3 ? 384 : ((layerBits == 2 || versionBits == 3) ? 1152 : 576);
    final int frameLen = layerBits == 3
        ? ((12 * bitrateKbps * 1000 ~/ sampleRate) + padding) * 4
        : ((samplesPerFrame ~/ 8) * bitrateKbps * 1000 ~/ sampleRate) + padding;
    if (frameLen < 4) return null;

    return (
      bitrateKbps: bitrateKbps,
      sampleRate: sampleRate,
      samplesPerFrame: samplesPerFrame,
      frameLen: frameLen,
      versionBits: versionBits,
      channelMode: channelMode,
    );
  }

  static AudioQuality? _detectMp3Quality(List<int> bytes, int startOffset) {
    for (int i = startOffset; i + 4 <= bytes.length; i++) {
      final frame = _parseMpegFrameHeader(bytes, i);
      if (frame == null) continue;

      final nextPos = i + frame.frameLen;
      final hasNextSlot = nextPos + 4 <= bytes.length;
      final nextFrame = hasNextSlot ? _parseMpegFrameHeader(bytes, nextPos) : null;
      if (hasNextSlot && nextFrame == null) {
        continue;
      }

      // 检查 VBR Xing / Info 帧头，防止首帧低码率占位帧误报 VBR 真实码率
      final sideInfoSize = frame.versionBits == 3
          ? (frame.channelMode == 3 ? 17 : 32)
          : (frame.channelMode == 3 ? 9 : 17);
      final xingPos = i + 4 + sideInfoSize;
      if (xingPos + 8 <= bytes.length) {
        final isXing = bytes[xingPos] == 0x58 &&
            bytes[xingPos + 1] == 0x69 &&
            bytes[xingPos + 2] == 0x6E &&
            bytes[xingPos + 3] == 0x67;
        final isInfo = bytes[xingPos] == 0x49 &&
            bytes[xingPos + 1] == 0x6E &&
            bytes[xingPos + 2] == 0x66 &&
            bytes[xingPos + 3] == 0x6F;
        if (isXing || isInfo) {
          final flags = (bytes[xingPos + 4] << 24) |
              (bytes[xingPos + 5] << 16) |
              (bytes[xingPos + 6] << 8) |
              bytes[xingPos + 7];
          if ((flags & 0x03) == 0x03 && xingPos + 16 <= bytes.length) {
            final frames = (bytes[xingPos + 8] << 24) |
                (bytes[xingPos + 9] << 16) |
                (bytes[xingPos + 10] << 8) |
                bytes[xingPos + 11];
            final totalBytes = (bytes[xingPos + 12] << 24) |
                (bytes[xingPos + 13] << 16) |
                (bytes[xingPos + 14] << 8) |
                bytes[xingPos + 15];
            if (frames > 0 && totalBytes > 0) {
              final vbrKbps = ((totalBytes * 8.0 * frame.sampleRate) /
                      (frames * frame.samplesPerFrame * 1000.0))
                  .round();
              if (vbrKbps > 0) {
                return vbrKbps < 192
                    ? AudioQuality.k128k
                    : AudioQuality.k320k;
              }
            }
          }
          if (nextFrame != null) {
            return nextFrame.bitrateKbps < 192
                ? AudioQuality.k128k
                : AudioQuality.k320k;
          }
        }
      }

      return frame.bitrateKbps < 192 ? AudioQuality.k128k : AudioQuality.k320k;
    }
    return null;
  }

  Future<void> _executeRealPlay(
    Track track, {
    Set<String>? initialExcludedSources,
  }) async {
    _maybeRequestAndroidNotificationPermissionOnce();
    final session = ++_playSessionId;
    _updateLoadingState(() {
      _transitioningSessionId = session;
    });
    final cancelToken = _resetActiveResolveCancelToken('切换曲目: ${track.id}');
    _autoSkipTimer?.cancel();
    if (initialExcludedSources == null || initialExcludedSources.isEmpty) {
      _autoFailoverExcluded.remove(track.id);
    }
    final bool isInMemoryTestBackend =
        isRunningInTest &&
            _backend is InMemoryAudioPlayerBackend &&
            streamResolverOverride == null;
    final excludedSources = <String>{
      ...?initialExcludedSources?.map((e) => e.trim().toLowerCase()),
    };
    final attemptedUrls = <String>{};
    String? lastAttemptedSource;
    try {
      _playbackNotice = null;
      _actualQuality = null;

      // 0. 本地文件优先直接播放，不经过网络音源解析
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        final rawPath = track.localPath!;
        final isLocalFsPath = !kIsWeb &&
            !rawPath.startsWith('content://') &&
            !rawPath.startsWith('asset:') &&
            !rawPath.startsWith('http://') &&
            !rawPath.startsWith('https://');
        if (isLocalFsPath && !File(rawPath).existsSync()) {
          throw FileSystemException('本地音频文件不存在或已被移除', rawPath);
        }
        _actualQuality = await _detectLocalAudioQuality(rawPath);
        if (_isDisposed || session != _playSessionId) return;
        await _backend.play(rawPath);
        if (_isDisposed || session != _playSessionId) return;

        final restorePos = _consumePendingRestorePosition();
        if (restorePos != null && restorePos > Duration.zero) {
          await _backend.seek(restorePos);
          if (_isDisposed || session != _playSessionId) return;
          _position = restorePos;
          _lastNotifiedPosition = restorePos;
          positionListenable.value = restorePos;
          _syncActiveLyricLine(restorePos, force: true);
        }

        await _backend.resume().catchError((_) {});
        if (_isDisposed || session != _playSessionId) return;
        _updateLoadingState(() {
          _isPlaying = true;
          _transitioningSessionId = null;
          _currentLoadedTrackId = track.id;
          _consecutiveFailures = 0;
        });
        await _backend.setVolume(volume);
        if (_isDisposed || session != _playSessionId) return;
        _syncAudioEffectsToBackend();
        _syncNowPlayingMetadata(true, overrideTrack: track);
        WindowsTrayService.instance.updateTooltip(track);
        _persistQueueSnapshot();
        notifyListeners();
        return;
      }

      final String? playUrl = track.audioUrl;
      ResolvedAudioStream? resolvedStream;
      final bool isExplicitFailureProbe = track.source == 'test-fail';

      // 无头测试且使用内存模拟声卡时，空外链预设曲目直接走本地模拟 URI 避免无网超时与孤儿 Timer
      if (isInMemoryTestBackend &&
          !isExplicitFailureProbe &&
          (playUrl == null || playUrl.isEmpty)) {
        await _playResolvedStream(
          track,
          ResolvedAudioStream(
            url: 'memory://inmemory/${track.id}.mp3',
            actualSource: track.source,
            actualQuality: LxSourceEngine.instance.preferredQuality,
            isPreview: track.isPreview,
          ),
          session,
        );
        return;
      }

      // 只要曲目自带的是 30 秒试听链接或空链/已知失效代理，均强制先走多源完整流解析，防止 30s 试听抢占完整版
      final bool isPreviewUrl = track.isPreview ||
          (playUrl != null &&
              (playUrl.contains('mzstatic.com') ||
                  playUrl.contains('apple.com')));
      final bool isUnusableUrl = playUrl == null ||
          playUrl.isEmpty ||
          isPreviewUrl ||
          excludedSources.isNotEmpty ||
          OnlineMusicService.isPoisonedAudioUrl(playUrl) ||
          playUrl.contains('music.163.com/song/media/outer/url') ||
          playUrl.contains('soundhelix.com');

      if (isUnusableUrl) {
        resolvedStream = await _resolveStreamForPlay(
          track,
          forceRefresh: excludedSources.isNotEmpty,
          cancelToken: cancelToken,
          excludedSources: excludedSources.isEmpty ? null : excludedSources,
        );
        if (_isDisposed || session != _playSessionId) return;
        if ((resolvedStream == null || resolvedStream.url.isEmpty) &&
            isInMemoryTestBackend &&
            !isExplicitFailureProbe) {
          resolvedStream = ResolvedAudioStream(
            url: 'memory://inmemory/${track.id}.mp3',
            actualSource: track.source,
            actualQuality: LxSourceEngine.instance.preferredQuality,
          );
        }
      } else if (!isInMemoryTestBackend && streamResolverOverride == null) {
        // 正式真机对已有完整外链执行重定向展开与首包魔数门禁，并对齐首选音质门槛
        final probe = await OnlineMusicService.probeAudioStreamMagic(
          playUrl,
          cancelToken: cancelToken,
          fallbackQuality: _inferQualityFromUrl(playUrl),
        );
        if (_isDisposed || session != _playSessionId) return;

        final rawLanded = (probe.resolvedUrl ?? '').trim();
        final landedUrl = rawLanded.isNotEmpty
            ? OnlineMusicService.upgradeToSecureUrl(rawLanded)
            : '';
        final bool isValidLanded = probe.isValid &&
            landedUrl.isNotEmpty &&
            !OnlineMusicService.isPoisonedAudioUrl(landedUrl) &&
            !landedUrl.contains('mzstatic.com') &&
            !landedUrl.contains('apple.com');

        if (isValidLanded) {
          final rawDetected = probe.detectedQuality;
          final AudioQuality probedQuality =
              (rawDetected == AudioQuality.flac24bit ||
                      rawDetected == AudioQuality.flac)
                  ? rawDetected!
                  : OnlineMusicService.inferQualityFromUrl(
                      landedUrl,
                      fallback: rawDetected ?? _inferQualityFromUrl(landedUrl),
                    );
          final probedStream = ResolvedAudioStream(
            url: landedUrl,
            actualSource: _inferSourceFromUrl(landedUrl, track.source),
            actualQuality: probedQuality,
            isPreview: false,
          );
          final preferredQuality = LxSourceEngine.instance.preferredQuality;
          if (probedQuality.bitrate >= preferredQuality.bitrate) {
            resolvedStream = probedStream;
          } else {
            final upgraded = await _resolveStreamForPlay(
              track.copyWith(audioUrl: ''),
              forceRefresh: true,
              cancelToken: cancelToken,
              excludedSources: excludedSources.isEmpty ? null : excludedSources,
            );
            if (_isDisposed || session != _playSessionId) return;
            if (upgraded != null &&
                upgraded.url.isNotEmpty &&
                !upgraded.isPreview &&
                !upgraded.url.contains('mzstatic.com') &&
                !upgraded.url.contains('apple.com') &&
                upgraded.actualQuality.bitrate >= probedQuality.bitrate) {
              resolvedStream = upgraded;
            } else {
              resolvedStream = probedStream;
            }
          }
        } else {
          resolvedStream = await _resolveStreamForPlay(
            track.copyWith(audioUrl: ''),
            forceRefresh: true,
            cancelToken: cancelToken,
            excludedSources: excludedSources.isEmpty ? null : excludedSources,
          );
        }
      } else {
        resolvedStream = ResolvedAudioStream(
          url: playUrl,
          actualSource: _inferSourceFromUrl(playUrl, track.source),
          actualQuality: _inferQualityFromUrl(playUrl),
          isPreview: track.isPreview,
        );
      }

      if (_isDisposed || session != _playSessionId) return;

      if (resolvedStream != null && resolvedStream.url.isNotEmpty) {
        lastAttemptedSource = resolvedStream.actualSource;
        attemptedUrls.add(resolvedStream.url);
        await _playResolvedStream(track, resolvedStream, session);
        return;
      }
      throw Exception('全网音源暂未匹配到有效可播放音频流');
    } catch (e) {
      if (_isDisposed || session != _playSessionId) return;
      if (e is DioException && e.type == DioExceptionType.cancel) return;
      debugPrint('[AudioPlayerService] 初始音频播放失败: $e');

      // 本地文件死链/权限失效：明确停止并报错提示，不走在线重试
      if (track.localPath != null && track.localPath!.isNotEmpty) {
        _isPlaying = false;
        _currentLoadedTrackId = null;
        _setPlaybackNotice(
          '本地音频文件不存在或无法读取，无法播放「${track.title}」',
          autoDismissSeconds: isRunningInTest ? 0 : 4,
        );
        _syncNowPlayingMetadata(false, overrideTrack: track);
        notifyListeners();
        return;
      }

      // 2. 在线播放失败时，自动将失败音源加入排除集并逐源故障转移重试（最多 3 轮）
      if (track.source != 'test-fail' && lastAttemptedSource != null) {
        final badSrc = lastAttemptedSource.trim().toLowerCase();
        if (badSrc.isNotEmpty) {
          excludedSources.add(badSrc);
        }
        for (int attempt = 0; attempt < 3; attempt++) {
          if (_isDisposed || session != _playSessionId) return;
          try {
            OnlineMusicService.clearUrlCache();
            final fallbackStream = await _resolveStreamForPlay(
              track,
              forceRefresh: true,
              cancelToken: cancelToken,
              excludedSources: Set<String>.from(excludedSources),
            );
            if (_isDisposed || session != _playSessionId) return;
            if (fallbackStream == null || fallbackStream.url.isEmpty) {
              break;
            }
            final nextSrc = fallbackStream.actualSource.trim().toLowerCase();
            if (attemptedUrls.contains(fallbackStream.url)) {
              if (nextSrc.isNotEmpty) excludedSources.add(nextSrc);
              continue;
            }
            attemptedUrls.add(fallbackStream.url);
            lastAttemptedSource = fallbackStream.actualSource;
            _actualQuality = fallbackStream.actualQuality;
            await _playResolvedStream(track, fallbackStream, session);
            if (!_isDisposed && session == _playSessionId) {
              _setPlaybackNotice(
                '原音源暂不可播，已自动切换至「${formatSourceDisplayName(fallbackStream.actualSource)}」',
                autoDismissSeconds: isRunningInTest ? 0 : 3,
              );
              notifyListeners();
            }
            return;
          } catch (retryErr) {
            if (retryErr is DioException &&
                retryErr.type == DioExceptionType.cancel) {
              return;
            }
            final failedRetrySrc = (lastAttemptedSource ?? '').trim().toLowerCase();
            if (failedRetrySrc.isNotEmpty) {
              excludedSources.add(failedRetrySrc);
            }
            debugPrint('[AudioPlayerService] 第 ${attempt + 1} 轮自动换源重试异常: $retryErr');
          }
        }
      }

      if (_isDisposed || session != _playSessionId) return;

      // 3. 仅在网络层确认连通且全网业务侧无可用音频流时（排除断网/超时抖动及连跳场景），
      // 才将其从当日日推列表与缓存中自动摘除，并给用户清晰浮动提示后快速跳播下一首 (500ms)
      final isTransportFailure = OnlineMusicService.isNetworkOrTimeoutError(e);
      if (track.source != 'test-fail' &&
          (track.localPath == null || track.localPath!.isEmpty) &&
          !isTransportFailure &&
          _consecutiveFailures == 0 &&
          OnlineMusicService.isLastResolveConfirmedUnplayable(track.id)) {
        unawaited(
          DailyRecommendService.instance.markTrackTemporarilyUnplayable(track.id),
        );
      }
      _consecutiveFailures++;
      if (_consecutiveFailures >= 5) {
        _setPlaybackNotice(
          '连续多首歌曲全网暂无可播放音频，已为您自动暂停播放',
          autoDismissSeconds: isRunningInTest ? 0 : 5,
        );
        _isPlaying = false;
        _consecutiveFailures = 0;
        _syncNowPlayingMetadata(false, overrideTrack: track);
        if (!_isDisposed) notifyListeners();
        return;
      }

      _setPlaybackNotice(
        '「${track.title}」全网音源暂不可用，已自动跳播下一首',
        autoDismissSeconds: isRunningInTest ? 0 : 3,
      );
      _autoSkipTimer?.cancel();
      if (_isDisposed) return;
      _autoSkipTimer = Timer(const Duration(milliseconds: 500), () {
        if (_isDisposed || session != _playSessionId || _playlist.isEmpty || !_isPlaying) return;
        next();
      });
    } finally {
      _updateLoadingState(() {
        if (_transitioningSessionId == session) {
          _transitioningSessionId = null;
        }
      });
    }
  }

  /// 依据解析出的物理音频直链，诚实推断真实的声学音源标签
  static String _inferSourceFromUrl(String url, String originalSource) {
    if (url.contains('kuwo.cn')) return 'kuwo-sq';
    if (url.contains('126.net') || url.contains('163.com')) return 'netease-online';
    if (url.contains('qq.com') || url.contains('tencent.com')) return 'qq-online';
    if (url.contains('kugou.com')) return 'kugou-online';
    if (url.contains('migu.cn')) return 'migu-online';
    if (url.contains('apple.com') || url.contains('mzstatic.com')) return 'itunes-preview';
    if (url.contains('mellow') || originalSource.contains('preset') || originalSource.contains('mellow')) return 'mellow-preset';
    return originalSource;
  }

  /// 主动为当前歌曲或指定歌曲切换音源 (诚实返回解析结果，目标源失败绝不拿其他源假冒)
  Future<bool> switchSource(Track track, String newSource) async {
    if (_isSwitchingSource) {
      debugPrint('[AudioPlayerService] 音源切换中，忽略高频重复触发');
      return false;
    }
    final session = ++_playSessionId;
    _updateLoadingState(() {
      _isSwitchingSource = true;
      _transitioningSessionId = session;
    });
    final cancelToken = _resetActiveResolveCancelToken('切换音源: $newSource');
    final currentPos = _position;
    final isCurrent = currentTrack?.id == track.id;
    try {
      final resolved = await OnlineMusicService.resolveAudioStreamFromSpecificSource(
        track.title,
        track.artist,
        newSource,
        trackId: track.id,
        cancelToken: cancelToken,
      );

      if (_isDisposed || session != _playSessionId) return false;

      if (resolved != null && resolved.url.isNotEmpty) {
        final safeNewUrl = OnlineMusicService.upgradeToSecureUrl(resolved.url);
        final bool isItunesPreview = resolved.isPreview ||
            newSource.contains('itunes') ||
            safeNewUrl.contains('mzstatic.com') ||
            safeNewUrl.contains('apple.com');
        final idx = _playlist.indexWhere((t) => t.id == track.id);
        final existingLyrics = idx != -1
            ? _playlist[idx].lyrics
            : ((isCurrent && _playlist.isNotEmpty && _currentIndex < _playlist.length)
                ? _playlist[_currentIndex].lyrics
                : const <LyricLine>[]);
        final latestLyrics =
            existingLyrics.isNotEmpty ? existingLyrics : track.lyrics;
        final updated = track.copyWith(
          source: resolved.actualSource.isNotEmpty ? resolved.actualSource : newSource,
          audioUrl: safeNewUrl,
          isPreview: isItunesPreview,
          lyrics: latestLyrics,
        );
        if (idx != -1) {
          _playlist[idx] = updated;
        }
        if (isCurrent) {
          if (idx == -1 && _playlist.isNotEmpty && _currentIndex < _playlist.length) {
            _playlist[_currentIndex] = updated;
          }
          _actualQuality = resolved.actualQuality;
          await _backend.play(safeNewUrl, headers: resolved.headers);
          if (_isDisposed || session != _playSessionId) return false;

          // iTunes 官方试听仅 30 秒，切入时跳过超界 seek
          if (isItunesPreview && currentPos >= const Duration(seconds: 30)) {
            _position = Duration.zero;
            _lastNotifiedPosition = Duration.zero;
            positionListenable.value = Duration.zero;
          } else if (currentPos > Duration.zero) {
            await _backend.seek(currentPos);
            if (_isDisposed || session != _playSessionId) return false;
          }

          await _backend.resume().catchError((_) {});
          if (_isDisposed || session != _playSessionId) return false;
          _updateLoadingState(() {
            _isPlaying = true;
            _transitioningSessionId = null;
            _currentLoadedTrackId = updated.id;
            _consecutiveFailures = 0;
          });
          _syncAudioEffectsToBackend();
          _syncNowPlayingMetadata(true, overrideTrack: updated);
          _syncActiveLyricLine(_position, force: true);
        }
        _persistQueueSnapshot();
        _setPlaybackNotice('已成功切换至【${formatSourceDisplayName(newSource)}】音源播放', autoDismissSeconds: 3);
        notifyListeners();
        _loadLyricIfNeed(updated, force: latestLyrics.isEmpty);
        return true;
      }
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.cancel) {
        return false;
      }
      debugPrint('[AudioPlayerService] 主动切换音源失败: $e');
    } finally {
      _updateLoadingState(() {
        if (_transitioningSessionId == session) {
          _transitioningSessionId = null;
        }
        _isSwitchingSource = false;
      });
    }
    if (_isDisposed || session != _playSessionId) return false;
    _setPlaybackNotice('切换音源失败，【${formatSourceDisplayName(newSource)}】暂未收录该歌曲', autoDismissSeconds: 4);
    notifyListeners();
    return false;
  }

  /// 统一应用全局首选音质偏好：清理 URL 缓存与预解析；若当前在线曲目正在播放或已暂停装载，按新音质全源重新解析并保持进度与播放/暂停态
  Future<bool> applyPreferredQuality(
    AudioQuality quality, {
    bool reloadCurrentOnlineTrack = true,
  }) async {
    if (_isDisposed) return false;

    LxSourceEngine.instance.setPreferredQuality(quality);
    OnlineMusicService.clearUrlCache();
    _preResolvedTrackKey = null;
    final preToken = _preResolveCancelToken;
    _preResolveCancelToken = null;
    if (preToken != null && !preToken.isCancelled) {
      preToken.cancel('首选音质已变更，取消预解析');
    }

    final track = currentTrack;
    final isLocalTrack =
        track != null && track.localPath != null && track.localPath!.isNotEmpty;
    final isNotActiveInBackend =
        track == null || (!_isPlaying && _currentLoadedTrackId != track.id);

    _clearQueuedOnlineAudioUrls(
      preserveIndex: isNotActiveInBackend ? null : _currentIndex,
    );

    if (!reloadCurrentOnlineTrack ||
        track == null ||
        isLocalTrack ||
        isNotActiveInBackend) {
      if (!isLocalTrack || isNotActiveInBackend) {
        _actualQuality = null;
      }
      notifyListeners();
      return true;
    }

    final wasPlaying = _isPlaying;
    final savedPos = _position;
    final session = ++_playSessionId;
    _updateLoadingState(() {
      _transitioningSessionId = session;
    });
    final cancelToken = _resetActiveResolveCancelToken(
      '切换首选音质: ${quality.value}',
    );

    try {
      final cleanTrack = track.copyWith(audioUrl: '');
      final resolved = await _resolveStreamForPlay(
        cleanTrack,
        forceRefresh: true,
        cancelToken: cancelToken,
      );
      if (_isDisposed || session != _playSessionId) return false;

      if (resolved == null || resolved.url.isEmpty) {
        _setPlaybackNotice(
          '暂未找到「${_formatQualityLabel(quality)}」可用音源，保持当前音质播放',
          autoDismissSeconds: isRunningInTest ? 0 : 3,
        );
        notifyListeners();
        return false;
      }

      final shouldKeepPlaying = wasPlaying || _isPlaying;
      final safeUrl = OnlineMusicService.upgradeToSecureUrl(resolved.url);
      final isPreviewStream = resolved.isPreview ||
          safeUrl.contains('mzstatic.com') ||
          safeUrl.contains('apple.com');
      if (!track.isPreview && isPreviewStream) {
        _setPlaybackNotice(
          '暂未找到「${_formatQualityLabel(quality)}」完整音源，保持当前音质播放',
          autoDismissSeconds: isRunningInTest ? 0 : 3,
        );
        notifyListeners();
        return false;
      }
      final activeSource = resolved.actualSource.isNotEmpty
          ? resolved.actualSource
          : _inferSourceFromUrl(safeUrl, track.source);
      final isResolvedFullSource =
          !isPreviewStream && !safeUrl.startsWith('memory://');
      final idx = _playlist.indexWhere((t) => t.id == track.id);
      final existingLyrics =
          idx != -1 ? _playlist[idx].lyrics : const <LyricLine>[];
      final latestLyrics =
          existingLyrics.isNotEmpty ? existingLyrics : track.lyrics;
      final updatedTrack = track.copyWith(
        audioUrl: safeUrl,
        source: activeSource,
        isPreview:
            isResolvedFullSource ? false : (isPreviewStream || track.isPreview),
        lyrics: latestLyrics,
      );
      if (idx != -1) {
        _playlist[idx] = updatedTrack;
      }

      if (!shouldKeepPlaying) {
        _preservePausedSessionId = session;
      }
      await _backend.play(safeUrl, headers: resolved.headers);
      if (_isDisposed || session != _playSessionId) return false;

      _actualQuality = resolved.actualQuality;

      final targetPos = (isPreviewStream && savedPos >= const Duration(seconds: 30))
          ? Duration.zero
          : savedPos;
      if (targetPos > Duration.zero) {
        await _backend.seek(targetPos);
        if (_isDisposed || session != _playSessionId) return false;
      }
      _position = targetPos;
      _lastNotifiedPosition = targetPos;
      positionListenable.value = targetPos;

      if (shouldKeepPlaying) {
        await _backend.resume().catchError((e) {
          debugPrint('[AudioPlayerService] 切音质恢复播放忽略异常: $e');
        });
      } else {
        await _backend.pause().catchError((e) {
          debugPrint('[AudioPlayerService] 切音质维持暂停忽略异常: $e');
        });
      }
      if (_isDisposed || session != _playSessionId) return false;

      if (_preservePausedSessionId == session) {
        _preservePausedSessionId = null;
      }
      _updateLoadingState(() {
        _isPlaying = shouldKeepPlaying;
        _transitioningSessionId = null;
        _currentLoadedTrackId = updatedTrack.id;
        _consecutiveFailures = 0;
      });

      await _backend.setVolume(volume);
      if (_isDisposed || session != _playSessionId) return false;

      _syncAudioEffectsToBackend();
      _syncActiveLyricLine(_position, force: true);
      _syncNowPlayingMetadata(shouldKeepPlaying, overrideTrack: updatedTrack);
      WindowsTrayService.instance.updateTooltip(updatedTrack);
      _persistQueueSnapshot();
      _setPlaybackNotice(
        '已切换至「${_formatQualityLabel(resolved.actualQuality)}」音质',
        autoDismissSeconds: isRunningInTest ? 0 : 3,
      );
      notifyListeners();
      return true;
    } catch (e) {
      if (e is DioException && e.type == DioExceptionType.cancel) {
        return false;
      }
      debugPrint('[AudioPlayerService] 切换首选音质失败: $e');
      if (_isDisposed || session != _playSessionId) return false;
      _setPlaybackNotice(
        '切换「${_formatQualityLabel(quality)}」失败，保持当前音频播放',
        autoDismissSeconds: isRunningInTest ? 0 : 3,
      );
      notifyListeners();
      return false;
    } finally {
      if (_preservePausedSessionId == session) {
        _preservePausedSessionId = null;
      }
      _updateLoadingState(() {
        if (_transitioningSessionId == session) {
          _transitioningSessionId = null;
        }
      });
    }
  }

  static String formatSourceDisplayName(String source) {
    const builtinPlaceholderIds = <String>{
      'lx_default_aggregate',
      'lx_sixyin',
      'lx_huibq',
      'lx_ikun',
    };
    final lookupId = source.startsWith('lx-') ? source.substring(3) : source;
    final drv = LxSourceEngine.instance.getDriver(lookupId);
    final isPlaceholderDrv =
        drv is LxCustomScriptDriver && drv.isTemplatePlaceholder;
    if (drv != null &&
        !drv.metadata.isBuiltIn &&
        !builtinPlaceholderIds.contains(drv.metadata.id) &&
        !isPlaceholderDrv &&
        drv.metadata.name.trim().isNotEmpty) {
      return drv.metadata.name;
    }
    if (lookupId == 'lx_xinghai' || source.contains('lx_xinghai')) {
      return '星海音乐源';
    }
    if (lookupId == 'lx_xigua' || source.contains('lx_xigua')) {
      return '西瓜聚合源';
    }
    if (lookupId == 'lx_yuxi' || source.contains('lx_yuxi')) {
      return '屿溪音源';
    }
    if (lookupId == 'lx_qingliang' || source.contains('lx_qingliang')) {
      return '轻量音源';
    }
    if (source.contains('sixyin')) return '六音无损源';
    if (source.contains('huibq')) return 'Huibq无损源';
    if (source.contains('ikun')) return 'ikun加速源';
    if (source.contains('lx_official') || source == 'lx_official_builtin') return '落雪官方源';
    if (source.contains('alger')) return 'Alger官方源';
    if (source.contains('kuwo') || source == 'kw') return '酷我高保真';
    if (source.contains('netease') || source == 'wy') return '网易云音乐';
    if (source.contains('qq') || source.contains('tx') || source.contains('tencent')) return 'QQ音乐';
    if (source.contains('kugou') || source == 'kg') return '酷狗音乐';
    if (source.contains('migu') || source == 'mg') return '咪咕音乐';
    if (source.contains('itunes')) return 'iTunes官方';
    if (source.contains('preset')) return '原生高保真';
    if (source.contains('mellow')) return '润音官方保真源';
    if (source.contains('lx') || source.contains('custom') || source.contains('script')) return '落雪扩展源';
    if (source.contains('local')) return '本地音频';
    return '内置音源';
  }

  int? _findNextUnblockedIndex({required int startFrom, required int step}) {
    if (_playlist.isEmpty) return null;
    final len = _playlist.length;
    for (int offset = 0; offset < len; offset++) {
      final candidate = (startFrom + step * offset) % len;
      final normalized = candidate < 0 ? candidate + len : candidate;
      if (!_blockedTrackIds.contains(_playlist[normalized].id)) {
        return normalized;
      }
    }
    return null;
  }

  /// 基于 Fisher-Yates 洗牌算法生成全队列不重复播放序列
  void _rebuildShuffleOrder({int? anchorIndex}) {
    final unblocked = <int>[];
    for (int i = 0; i < _playlist.length; i++) {
      if (!_blockedTrackIds.contains(_playlist[i].id)) {
        unblocked.add(i);
      }
    }
    if (unblocked.isEmpty) {
      _shuffledOrder = [];
      _shuffleCursor = -1;
      return;
    }
    final rng = Random();
    final hasValidAnchor = anchorIndex != null && unblocked.contains(anchorIndex);
    final rest = hasValidAnchor
        ? unblocked.where((i) => i != anchorIndex).toList()
        : List<int>.from(unblocked);
    for (int i = rest.length - 1; i > 0; i--) {
      final j = rng.nextInt(i + 1);
      final tmp = rest[i];
      rest[i] = rest[j];
      rest[j] = tmp;
    }
    if (hasValidAnchor) {
      _shuffledOrder = [anchorIndex, ...rest];
      _shuffleCursor = 0;
    } else {
      _shuffledOrder = rest;
      _shuffleCursor = -1;
    }
  }

  /// 预览下一首曲目下标（只读不移动洗牌游标，供后台预解析使用）
  int? _peekNextIndex() {
    if (_playlist.isEmpty) return null;
    if (_mode == PlaybackMode.singleLoop) return _currentIndex;
    if (_mode == PlaybackMode.shuffle) {
      if (_shuffledOrder.isNotEmpty &&
          _shuffleCursor >= 0 &&
          _shuffleCursor + 1 < _shuffledOrder.length) {
        final nextIdx = _shuffledOrder[_shuffleCursor + 1];
        if (nextIdx >= 0 &&
            nextIdx < _playlist.length &&
            !_blockedTrackIds.contains(_playlist[nextIdx].id)) {
          return nextIdx;
        }
      }
      return null;
    }
    final start = (_currentIndex + 1) % _playlist.length;
    return _findNextUnblockedIndex(startFrom: start, step: 1);
  }

  int? _pickNextIndex({required int step}) {
    if (_playlist.isEmpty) return null;
    if (_mode == PlaybackMode.shuffle) {
      final unblockedSet = <int>{};
      for (int i = 0; i < _playlist.length; i++) {
        if (!_blockedTrackIds.contains(_playlist[i].id)) {
          unblockedSet.add(i);
        }
      }
      if (unblockedSet.isEmpty) return null;
      if (unblockedSet.length == 1) {
        final single = unblockedSet.first;
        _shuffledOrder = [single];
        _shuffleCursor = 0;
        return single;
      }

      final orderSet = _shuffledOrder.toSet();
      final orderIsSynced = _shuffledOrder.length == unblockedSet.length &&
          orderSet.length == unblockedSet.length &&
          orderSet.containsAll(unblockedSet);
      if (!orderIsSynced) {
        _rebuildShuffleOrder(
          anchorIndex: unblockedSet.contains(_currentIndex) ? _currentIndex : null,
        );
      }

      if (_shuffleCursor < 0 ||
          _shuffleCursor >= _shuffledOrder.length ||
          _shuffledOrder[_shuffleCursor] != _currentIndex) {
        final located = _shuffledOrder.indexOf(_currentIndex);
        if (located != -1) {
          _shuffleCursor = located;
        } else if (_shuffledOrder.isNotEmpty) {
          _shuffleCursor = 0;
        }
      }

      if (step > 0) {
        if (_shuffleCursor + 1 < _shuffledOrder.length) {
          _shuffleCursor++;
          return _shuffledOrder[_shuffleCursor];
        }
        // 当前轮次全部播完：开启新一轮 Fisher-Yates 洗牌并尽量避免首尾连播同一首
        _rebuildShuffleOrder();
        if (_shuffledOrder.length > 1 && _shuffledOrder.first == _currentIndex) {
          final tmp = _shuffledOrder[0];
          _shuffledOrder[0] = _shuffledOrder.last;
          _shuffledOrder[_shuffledOrder.length - 1] = tmp;
        }
        _shuffleCursor = 0;
        return _shuffledOrder[0];
      } else {
        if (_shuffleCursor > 0) {
          _shuffleCursor--;
          return _shuffledOrder[_shuffleCursor];
        }
        if (_shuffledOrder.isNotEmpty) {
          _shuffleCursor = _shuffledOrder.length - 1;
          return _shuffledOrder[_shuffleCursor];
        }
        return null;
      }
    }
    final start = (_currentIndex + step + _playlist.length) % _playlist.length;
    return _findNextUnblockedIndex(startFrom: start, step: step);
  }

  void next() {
    if (_playlist.isEmpty) return;
    final nextIdx = _pickNextIndex(step: 1);
    if (nextIdx == null) {
      _setPlaybackNotice('当前列表歌曲均已被屏蔽，已自动暂停播放', autoDismissSeconds: 4);
      pause();
      return;
    }
    _currentIndex = nextIdx;
    _startTrackAtCurrentIndex();
  }

  void previous() {
    if (_playlist.isEmpty) return;
    final prevIdx = _pickNextIndex(step: -1);
    if (prevIdx == null) {
      _setPlaybackNotice('当前列表歌曲均已被屏蔽，已自动暂停播放', autoDismissSeconds: 4);
      pause();
      return;
    }
    final unblockedCount =
        _playlist.where((t) => !_blockedTrackIds.contains(t.id)).length;
    if (unblockedCount <= 1 || prevIdx == _currentIndex) {
      seek(Duration.zero);
      return;
    }
    _currentIndex = prevIdx;
    _startTrackAtCurrentIndex();
  }

  void seek(Duration target) {
    final curDuration = duration;
    if (target < Duration.zero) {
      _position = Duration.zero;
    } else if (curDuration > Duration.zero && target > curDuration) {
      _position = curDuration;
    } else {
      _position = target;
    }
    _lastSeekTarget = _position;
    _seekGuardUntil = DateTime.now().add(const Duration(milliseconds: 400));
    _lastNotifiedPosition = _position;
    if (!_isPlaying && _currentLoadedTrackId == null) {
      _pendingRestorePosition = _position > Duration.zero ? _position : null;
    }
    if (!_isDisposed) {
      positionListenable.value = _position;
    }
    try {
      _backend.seek(_position);
    } catch (e) {
      debugPrint('[AudioPlayerService] seek exception caught: $e');
    }
    unawaited(
      StorageService.instance.savePlaybackQueuePositionMs(_position.inMilliseconds),
    );
    _syncActiveLyricLine(_position, force: true);
    _syncNowPlayingMetadata(_isPlaying);
    notifyListeners();
  }

  /// 私人 FM / 听歌推荐：屏蔽指定曲目并自动跳过
  void blockTrack(String trackId) {
    final normalized = trackId.trim();
    if (normalized.isEmpty) return;
    final added = _blockedTrackIds.add(normalized);
    if (added) {
      _persistBlockedTrackIds();
      if (_mode == PlaybackMode.shuffle) {
        for (int i = _shuffledOrder.length - 1; i >= 0; i--) {
          final idx = _shuffledOrder[i];
          if (idx >= 0 && idx < _playlist.length && _playlist[idx].id == normalized) {
            _shuffledOrder.removeAt(i);
            if (i <= _shuffleCursor) {
              _shuffleCursor--;
            }
          }
        }
      }
    }
    if (currentTrack?.id == normalized) {
      final hasOtherUnblocked =
          _playlist.any((t) => !_blockedTrackIds.contains(t.id));
      if (hasOtherUnblocked) {
        next();
      } else {
        _setPlaybackNotice('该歌曲已加入屏蔽名单', autoDismissSeconds: 3);
        pause();
      }
      return;
    }
    if (added) {
      notifyListeners();
    }
  }

  /// 取消屏蔽指定曲目
  void unblockTrack(String trackId) {
    final normalized = trackId.trim();
    if (normalized.isEmpty) return;
    if (_blockedTrackIds.remove(normalized)) {
      if (_mode == PlaybackMode.shuffle) {
        for (int i = 0; i < _playlist.length; i++) {
          if (_playlist[i].id == normalized && !_shuffledOrder.contains(i)) {
            final insertStart = (_shuffleCursor + 1).clamp(0, _shuffledOrder.length);
            _shuffledOrder.insert(insertStart, i);
          }
        }
      }
      _persistBlockedTrackIds();
      notifyListeners();
    }
  }

  void toggleFavorite([String? trackId, Track? trackModel]) {
    final id = trackId ?? trackModel?.id ?? currentTrack?.id;
    if (id == null) return;
    if (_favoriteIds.contains(id)) {
      _favoriteIds.remove(id);
      _cachedFavoriteTracks.remove(id);
    } else {
      _favoriteIds.add(id);
      // 捕获实体并缓存持久化
      final targetTrack = trackModel ??
          (currentTrack?.id == id ? currentTrack : null) ??
          _playlist.where((t) => t.id == id).firstOrNull ??
          findKnownTrackById(id);
      if (targetTrack != null) {
        _cachedFavoriteTracks[id] = targetTrack;
      }
    }
    StorageService.instance.saveFavoriteIds(_favoriteIds);
    StorageService.instance.saveFavoriteTracks(_cachedFavoriteTracks.values.toList());
    notifyListeners();
  }

  bool isFavorite(String trackId) => _favoriteIds.contains(trackId);

  void setVolume(double val, {bool allowMobileOverride = false}) {
    _duckVolume = null;
    if (_usesSystemMediaVolumeOnly && !allowMobileOverride) {
      _volume = 1.0;
      _lastNonZeroVolume = 1.0;
      _backend.setVolume(1.0);
      notifyListeners();
      return;
    }
    _volume = val.clamp(0.0, 1.0);
    if (_volume > 0) _lastNonZeroVolume = _volume;
    _backend.setVolume(_volume);
    if (!_usesSystemMediaVolumeOnly) {
      StorageService.instance.saveVolume(_volume);
    }
    notifyListeners();
  }

  /// 应用语音闪避临时衰减音量（跨平台作用于音频流增益，不持久化覆盖用户基础音量）
  void applyDuckVolume(double targetVolume) {
    if (_isDisposed) return;
    _duckVolume = targetVolume.clamp(0.0, 1.0);
    _backend.setVolume(_duckVolume!);
    notifyListeners();
  }

  /// 解除语音闪避衰减并恢复基础音量
  void clearDuckVolume({bool notify = true}) {
    if (_isDisposed || _duckVolume == null) return;
    _duckVolume = null;
    _backend.setVolume(_volume);
    if (notify) {
      notifyListeners();
    }
  }

  void toggleMute({bool allowMobileOverride = false}) {
    if (volume > 0) {
      setVolume(0, allowMobileOverride: allowMobileOverride);
    } else {
      setVolume(_lastNonZeroVolume, allowMobileOverride: allowMobileOverride);
    }
  }

  void clearPlayHistory() {
    _playHistory.clear();
    StorageService.instance.clearPlayHistory();
    notifyListeners();
  }

  void clearHistory() => clearPlayHistory();

  void cyclePlaybackMode() {
    switch (_mode) {
      case PlaybackMode.sequence:
        _mode = PlaybackMode.singleLoop;
        _shuffledOrder = [];
        _shuffleCursor = -1;
        break;
      case PlaybackMode.singleLoop:
        _mode = PlaybackMode.shuffle;
        _rebuildShuffleOrder(anchorIndex: _playlist.isEmpty ? null : _currentIndex);
        break;
      case PlaybackMode.shuffle:
        _mode = PlaybackMode.sequence;
        _shuffledOrder = [];
        _shuffleCursor = -1;
        break;
    }
    _preResolvedTrackKey = null;
    StorageService.instance.savePlaybackMode(_mode.name);
    notifyListeners();
  }

  void setPlaybackMode(PlaybackMode mode) {
    _mode = mode;
    if (_mode == PlaybackMode.shuffle) {
      _rebuildShuffleOrder(anchorIndex: _playlist.isEmpty ? null : _currentIndex);
    } else {
      _shuffledOrder = [];
      _shuffleCursor = -1;
    }
    _preResolvedTrackKey = null;
    StorageService.instance.savePlaybackMode(_mode.name);
    notifyListeners();
  }

  // 队列操作
  void addToQueue(Track track) {
    _playlist.add(track);
    final newIdx = _playlist.length - 1;
    if (_mode == PlaybackMode.shuffle && !_blockedTrackIds.contains(track.id)) {
      if (_shuffledOrder.isEmpty) {
        _rebuildShuffleOrder(anchorIndex: _currentIndex);
      } else {
        final insertStart = (_shuffleCursor + 1).clamp(0, _shuffledOrder.length);
        final insertPos = insertStart + Random().nextInt(_shuffledOrder.length - insertStart + 1);
        _shuffledOrder.insert(insertPos, newIdx);
      }
    }
    _preResolvedTrackKey = null;
    _persistQueueSnapshot();
    notifyListeners();
  }

  void removeTrackAt(int index) {
    if (index < 0 || index >= _playlist.length) return;
    final removingCurrent = index == _currentIndex;
    final wasPlaying = _isPlaying;

    _playlist.removeAt(index);

    if (_playlist.isEmpty) {
      _currentIndex = 0;
      _seekGuardUntil = null;
      _lastSeekTarget = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _lastNotifiedPosition = Duration.zero;
      positionListenable.value = Duration.zero;
      _currentLoadedTrackId = null;
      _pendingRestorePosition = null;
      _preResolvedTrackKey = null;
      _shuffledOrder.clear();
      _shuffleCursor = -1;
      pause();
      _syncActiveLyricLine(Duration.zero, force: true);
      _syncNowPlayingMetadata(false, overrideTrack: null);
      _persistQueueSnapshot();
      notifyListeners();
      return;
    }

    // 同步平移随机洗牌序列中的下标与历史游标
    if (_shuffledOrder.isNotEmpty) {
      final posInShuffle = _shuffledOrder.indexOf(index);
      if (posInShuffle != -1) {
        _shuffledOrder.removeAt(posInShuffle);
        if (posInShuffle <= _shuffleCursor) {
          _shuffleCursor--;
        }
      }
      for (int i = 0; i < _shuffledOrder.length; i++) {
        if (_shuffledOrder[i] > index) {
          _shuffledOrder[i]--;
        }
      }
      if (_shuffleCursor >= _shuffledOrder.length) {
        _shuffleCursor = _shuffledOrder.length - 1;
      }
    }
    _preResolvedTrackKey = null;

    if (index < _currentIndex) {
      // 删除当前曲之前曲目：同步前移指针，不打断正在播放的歌曲
      _currentIndex--;
      _persistQueueSnapshot();
      notifyListeners();
      return;
    }

    if (removingCurrent) {
      // 删除正在播放的曲目：中止旧会话与在途网络请求，切入后继曲目
      _updateLoadingState(() {
        _playSessionId++;
        _transitioningSessionId = null;
      });
      _cancelActiveResolve('移除当前播放曲目');
      _autoSkipTimer?.cancel();
      _currentLoadedTrackId = null;
      _pendingRestorePosition = null;
      _seekGuardUntil = null;
      _lastSeekTarget = null;
      _position = Duration.zero;
      _duration = Duration.zero;
      _lastNotifiedPosition = Duration.zero;
      positionListenable.value = Duration.zero;
      if (_currentIndex >= _playlist.length) {
        _currentIndex = 0;
      }
      if (wasPlaying) {
        _startTrackAtCurrentIndex();
      } else {
        _duration = _playlist[_currentIndex].duration;
        unawaited(_backend.pause());
        _syncActiveLyricLine(Duration.zero, force: true);
        _syncNowPlayingMetadata(false);
        _persistQueueSnapshot();
        notifyListeners();
      }
      return;
    }

    _persistQueueSnapshot();
    notifyListeners();
  }

  void clearQueue() {
    _playlist.clear();
    _currentIndex = 0;
    _seekGuardUntil = null;
    _lastSeekTarget = null;
    _position = Duration.zero;
    _duration = Duration.zero;
    _lastNotifiedPosition = Duration.zero;
    positionListenable.value = Duration.zero;
    _currentLoadedTrackId = null;
    _pendingRestorePosition = null;
    _preResolvedTrackKey = null;
    _shuffledOrder.clear();
    _shuffleCursor = -1;
    _activeLyricTrackId = null;
    _activeLyricIndex = -1;
    _lyricRequestGeneration++;
    _isLoadingLyrics = false;
    _loadingLyricsTrackId = null;
    currentLyricLineListenable.value = '';
    pause();
    WindowsSmtcService.instance.clear();
    unawaited(_backend.clearNowPlaying());
    _persistQueueSnapshot();
  }

  // 睡眠定时器（每秒仅更新局部 sleepRemainingListenable，避免全树重绘）
  void startSleepTimer(int minutes, {bool pauseAfterCurrentSong = false}) {
    cancelSleepTimer();
    _sleepTimerMinutes = minutes;
    _pauseAfterCurrent = pauseAfterCurrentSong;
    _sleepTimerRemainingSeconds = max(0, minutes * 60);
    sleepRemainingListenable.value =
        Duration(seconds: _sleepTimerRemainingSeconds);

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_isDisposed) {
        timer.cancel();
        return;
      }
      if (_sleepTimerRemainingSeconds > 0) {
        _sleepTimerRemainingSeconds--;
        sleepRemainingListenable.value =
            Duration(seconds: _sleepTimerRemainingSeconds);
      } else {
        cancelSleepTimer();
        pause();
      }
    });
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerMinutes = null;
    _sleepTimerRemainingSeconds = 0;
    _pauseAfterCurrent = false;
    if (!_isDisposed) {
      sleepRemainingListenable.value = null;
    }
    notifyListeners();
  }

  void _loadBlockedTrackIds() {
    try {
      final storage = StorageService.instance;
      final prefs = storage.prefs;
      final standardIds = storage.getBlockedTrackIds();
      if (standardIds.isNotEmpty) {
        _blockedTrackIds
          ..clear()
          ..addAll(standardIds.map((e) => e.trim()).where((e) => e.isNotEmpty));
        if (prefs.containsKey(_prefsBlockedTrackIdsKey)) {
          unawaited(prefs.remove(_prefsBlockedTrackIdsKey));
        }
        return;
      }

      // 兼容迁移旧键：若标准键为空但旧键仍有残留数据时，迁入统一存储并清理旧键
      final legacyList = prefs.getStringList(_prefsBlockedTrackIdsKey);
      if (legacyList != null) {
        final migrated = legacyList
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toSet();
        _blockedTrackIds
          ..clear()
          ..addAll(migrated);
        if (migrated.isNotEmpty) {
          unawaited(storage.saveBlockedTrackIds(Set<String>.from(migrated)));
        }
        unawaited(prefs.remove(_prefsBlockedTrackIdsKey));
      } else {
        _blockedTrackIds.clear();
      }
    } catch (_) {}
  }

  void _persistBlockedTrackIds() {
    try {
      final storage = StorageService.instance;
      final prefs = storage.prefs;
      unawaited(storage.saveBlockedTrackIds(Set<String>.from(_blockedTrackIds)));
      if (prefs.containsKey(_prefsBlockedTrackIdsKey)) {
        unawaited(prefs.remove(_prefsBlockedTrackIdsKey));
      }
    } catch (_) {}
  }

  void _persistQueueSnapshot() {
    try {
      final storage = StorageService.instance;
      final prefs = storage.prefs;
      if (_playlist.isEmpty) {
        unawaited(storage.clearPlaybackQueue());
        if (prefs.containsKey(_prefsQueueSnapshotKey)) {
          unawaited(prefs.remove(_prefsQueueSnapshotKey));
        }
        return;
      }
      var startOffset = 0;
      if (_playlist.length > _maxPersistedQueueTracks) {
        startOffset = max(0, _currentIndex - 20);
        if (startOffset + _maxPersistedQueueTracks > _playlist.length) {
          startOffset = _playlist.length - _maxPersistedQueueTracks;
        }
      }
      final window = _playlist.skip(startOffset).take(_maxPersistedQueueTracks).toList();
      final mappedIndex = (_currentIndex - startOffset).clamp(0, max(0, window.length - 1)).toInt();
      unawaited(
        storage.savePlaybackQueue(
          window,
          currentIndex: mappedIndex,
          positionMs: _position.inMilliseconds,
        ),
      );
      if (prefs.containsKey(_prefsQueueSnapshotKey)) {
        unawaited(prefs.remove(_prefsQueueSnapshotKey));
      }
    } catch (_) {}
  }

  ({Map<String, List<LyricLine>> byId, Map<String, List<LyricLine>> byPath})
      _buildLocalLyricsIndex() {
    final byId = <String, List<LyricLine>>{};
    final byPath = <String, List<LyricLine>>{};

    void indexTracks(Iterable<Track> tracks) {
      for (final lt in tracks) {
        if (lt.lyrics.isEmpty ||
            LocalMusicService.hasLegacyPlaceholderLyrics(lt.lyrics)) {
          continue;
        }
        final unmodifiable = List<LyricLine>.unmodifiable(lt.lyrics);
        byId.putIfAbsent(lt.id, () => unmodifiable);
        final path = lt.localPath;
        if (path != null && path.isNotEmpty) {
          final norm = LocalMusicService.normalizeTrackPath(path);
          byPath.putIfAbsent(norm, () => unmodifiable);
        }
      }
    }

    indexTracks(LocalMusicService.instance.localTracks);
    final stored = StorageService.instance.getLocalTracks();
    if (stored != null && stored.isNotEmpty) {
      indexTracks(stored);
    }
    return (byId: byId, byPath: byPath);
  }

  List<LyricLine>? _lookupCachedLocalLyrics(
    Track track,
    Map<String, List<LyricLine>> byId,
    Map<String, List<LyricLine>> byPath,
  ) {
    final direct = byId[track.id];
    if (direct != null && direct.isNotEmpty) return direct;
    final path = track.localPath;
    if (path != null && path.isNotEmpty) {
      final norm = LocalMusicService.normalizeTrackPath(path);
      final byNormPath = byPath[norm];
      if (byNormPath != null && byNormPath.isNotEmpty) return byNormPath;
    }
    return null;
  }

  void _hydratePlaylistLyricsFromLocalLibrary() {
    if (_playlist.isEmpty) return;
    final index = _buildLocalLyricsIndex();
    if (index.byId.isEmpty && index.byPath.isEmpty) return;
    bool changed = false;
    for (int i = 0; i < _playlist.length; i++) {
      final item = _playlist[i];
      final needsHydrate = item.lyrics.isEmpty ||
          LocalMusicService.hasLegacyPlaceholderLyrics(item.lyrics);
      if (!needsHydrate) continue;
      final cached = _lookupCachedLocalLyrics(item, index.byId, index.byPath);
      if (cached != null && cached.isNotEmpty) {
        _playlist[i] = item.copyWith(lyrics: cached);
        changed = true;
      }
    }
    if (changed) {
      _syncActiveLyricLine(_position, force: true);
    }
  }

  void _restoreQueueSnapshot() {
    try {
      final storage = StorageService.instance;
      final prefs = storage.prefs;
      var restored = storage.getPlaybackQueue();
      var savedIndex = storage.getPlaybackQueueIndex();
      final savedPosMs = storage.getPlaybackQueuePositionMs();

      // 兼容迁移旧键：若分片/标准键为空但旧键仍有残留数据时，迁移至分片引擎并清理旧键
      if (restored.isEmpty) {
        final raw = prefs.getString(_prefsQueueSnapshotKey);
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map<String, dynamic>) {
            final rawTracks = decoded['tracks'];
            if (rawTracks is List && rawTracks.isNotEmpty) {
              final migrated = <Track>[];
              for (final item in rawTracks) {
                if (item is Map) {
                  final track = _deserializeTrackFromQueue(Map<String, dynamic>.from(item));
                  if (track != null) migrated.add(track);
                }
              }
              if (migrated.isNotEmpty) {
                restored = migrated;
                savedIndex = (decoded['currentIndex'] as num?)?.toInt() ?? 0;
                unawaited(
                  storage.savePlaybackQueue(
                    restored,
                    currentIndex: savedIndex.clamp(0, restored.length - 1).toInt(),
                  ),
                );
              }
            }
          }
          unawaited(prefs.remove(_prefsQueueSnapshotKey));
        }
      } else if (prefs.containsKey(_prefsQueueSnapshotKey)) {
        unawaited(prefs.remove(_prefsQueueSnapshotKey));
      }

      if (restored.isEmpty) return;

      final localLyricsIndex = _buildLocalLyricsIndex();
      bool queueSanitizedDirty = false;
      final sanitized = <Track>[];
      for (final t in restored) {
        if (t.id.isEmpty || t.title.isEmpty) continue;
        final hasLegacyLyrics =
            LocalMusicService.hasLegacyPlaceholderLyrics(t.lyrics);
        if (hasLegacyLyrics) {
          queueSanitizedDirty = true;
        }
        var cleanLyrics = hasLegacyLyrics ? const <LyricLine>[] : t.lyrics;
        bool hydratedFromLocal = false;
        if (cleanLyrics.isEmpty) {
          final cachedLocal = _lookupCachedLocalLyrics(
            t,
            localLyricsIndex.byId,
            localLyricsIndex.byPath,
          );
          if (cachedLocal != null && cachedLocal.isNotEmpty) {
            cleanLyrics = cachedLocal;
            hydratedFromLocal = true;
          }
        }
        final rawUrl = t.audioUrl;
        final needsClearUrl = rawUrl != null &&
            (rawUrl.isEmpty || OnlineMusicService.isPoisonedAudioUrl(rawUrl));
        if (needsClearUrl || hasLegacyLyrics || hydratedFromLocal) {
          sanitized.add(
            Track(
              id: t.id,
              title: t.title,
              artist: t.artist,
              album: t.album,
              coverUrl: t.coverUrl,
              duration: t.duration,
              source: t.source,
              audioUrl: needsClearUrl ? null : rawUrl,
              localPath: t.localPath,
              lyrics: cleanLyrics,
              isFavorite: t.isFavorite,
              isPreview: t.isPreview,
            ),
          );
        } else {
          sanitized.add(t);
        }
      }
      if (sanitized.isEmpty) return;

      _playlist
        ..clear()
        ..addAll(sanitized);
      _currentIndex = savedIndex.clamp(0, _playlist.length - 1).toInt();
      _duration = _playlist[_currentIndex].duration;
      _isPlaying = false;
      _currentLoadedTrackId = null;

      if (savedPosMs > 0) {
        final rawPos = Duration(milliseconds: savedPosMs);
        final targetDuration = _playlist[_currentIndex].duration;
        final capped = (targetDuration > Duration.zero && rawPos > targetDuration)
            ? targetDuration
            : rawPos;
        if (capped > Duration.zero) {
          _pendingRestorePosition = capped;
          _position = capped;
          _lastNotifiedPosition = capped;
          positionListenable.value = capped;
        }
      }

      if (_mode == PlaybackMode.shuffle) {
        _rebuildShuffleOrder(anchorIndex: _currentIndex);
      } else {
        _shuffledOrder = [];
        _shuffleCursor = -1;
      }

      _syncActiveLyricLine(_position, force: true);
      if (queueSanitizedDirty) {
        _persistQueueSnapshot();
      }
      final activeTrack = _playlist[_currentIndex];
      if (!isRunningInTest &&
          (activeTrack.lyrics.isEmpty ||
              LocalMusicService.hasLegacyPlaceholderLyrics(
                activeTrack.lyrics,
              ))) {
        _loadLyricIfNeed(activeTrack);
      }
    } catch (_) {}
  }

  static Track? _deserializeTrackFromQueue(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    final title = json['title']?.toString() ?? '';
    if (id.isEmpty || title.isEmpty) return null;
    final rawUrl = json['audioUrl']?.toString();
    final safeUrl = (rawUrl != null &&
            rawUrl.isNotEmpty &&
            !OnlineMusicService.isPoisonedAudioUrl(rawUrl))
        ? rawUrl
        : null;
    return Track(
      id: id,
      title: title,
      artist: json['artist']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      coverUrl: json['coverUrl']?.toString() ?? '',
      duration: Duration(milliseconds: (json['durationMs'] as num?)?.toInt() ?? 0),
      source: json['source']?.toString() ?? 'netease-online',
      audioUrl: safeUrl,
      localPath: json['localPath']?.toString(),
      isPreview: json['isPreview'] == true,
    );
  }

  void _recordHistory(Track track) {
    if (_isDisposed) return;
    _playHistory.removeWhere((t) => t.id == track.id);
    _playHistory.insert(0, track);
    if (_playHistory.length > 50) {
      _playHistory.removeLast();
    }
    StorageService.instance.savePlayHistory(_playHistory);
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _globalIslandOpId++;
    _globalIslandRefreshId++;
    _isUpdatingGlobalIsland = false;
    _updateLoadingState(() {
      _playSessionId++;
      _transitioningSessionId = null;
      _preservePausedSessionId = null;
      _isSwitchingSource = false;
    });
    LxSourceEngine.instance.removeListener(_onLxSourceEngineChanged);
    _cancelActiveResolve('AudioPlayerService 销毁释放');
    final preToken = _preResolveCancelToken;
    _preResolveCancelToken = null;
    if (preToken != null && !preToken.isCancelled) {
      preToken.cancel('AudioPlayerService 销毁释放');
    }
    _preResolvedTrackKey = null;
    _pendingRestorePosition = null;
    _seekGuardUntil = null;
    _lastSeekTarget = null;
    _lyricRequestGeneration++;
    _isLoadingLyrics = false;
    _loadingLyricsTrackId = null;
    DesktopFloatingLyricService.instance.detachPlaybackController(this);
    _shuffledOrder.clear();
    _shuffleCursor = -1;
    _positionSub?.cancel();
    _durationSub?.cancel();
    _playingSub?.cancel();
    _completeSub?.cancel();
    _mediaButtonSub?.cancel();
    _nativeSeekSub?.cancel();
    _playbackErrorSub?.cancel();
    _sleepTimer?.cancel();
    _playbackNoticeTimer?.cancel();
    _autoSkipTimer?.cancel();
    EqualizerManager.instance.removeListener(_onEqualizerChanged);
    if (EqualizerManager.globalEffectsApplier == _applyEffectsToBackend) {
      EqualizerManager.globalEffectsApplier = null;
    }
    positionListenable.dispose();
    sleepRemainingListenable.dispose();
    currentLyricLineListenable.dispose();
    _backend.dispose();
    WindowsSmtcService.instance.dispose();
    super.dispose();
  }
}
