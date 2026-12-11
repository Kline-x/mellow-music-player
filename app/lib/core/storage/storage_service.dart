import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../audio/track_model.dart';
import '../sources/online_music_service.dart';
import '../sync/webdav_sync_service.dart';
import 'sharded_file_store.dart';

/// 本地轻量化 KV 与异步分片存储持久化服务
///
/// 小体量配置与布尔开关仍存放于 SharedPreferences；
/// 大体积曲库、歌单、收藏、历史、队列与墓碑数据通过 [ShardedFileStore]
/// 异步分片至独立 `.json` 文件（支持 300ms 防抖、后台 Isolate 编解码与 `.tmp` 原子 rename），
/// 并 100% 保留既有同步读取与异步写入方法签名实现平滑升级。
class StorageService {
  static StorageService? _instance;
  static StorageService get instance => _instance ??= StorageService._();

  SharedPreferences? _prefs;
  final ShardedFileStore _shardStore = ShardedFileStore();

  /// 用于精确计算收藏/歌单增删变更与同步读取的最近内存镜像
  final Map<String, Track> _knownFavoriteTrackMap = {};
  Set<String>? _lastKnownFavoriteIds;
  List<ImportedPlaylist>? _lastKnownPlaylists;
  String? _lastTopHistoryTrackId;
  Map<String, int>? _cachedFavoriteTimestamps;
  Map<String, int>? _cachedPlaylistUpdatedAtMap;
  Map<String, int>? _cachedPlayHistoryTimestamps;
  String? _cachedDeviceId;
  Map<String, String>? _cachedPairedDeviceKeys;
  List<String> _memoryRecentRecommendedTrackIds = [];
  List<String> _memoryRecentRecommendedPlaylistIds = [];

  StorageService._();

  /// 允许在测试中注入 mock 或重置
  static void setMockInstance(StorageService mock) {
    _instance = mock;
  }

  /// 初始化存储引擎；可选传入 [shardDirectoryPath] 以指定分片目录（常用于单测隔离）
  Future<void> init([
    SharedPreferences? prefs,
    String? shardDirectoryPath,
  ]) async {
    _prefs = prefs ?? await SharedPreferences.getInstance();
    _knownFavoriteTrackMap.clear();
    _lastKnownFavoriteIds = null;
    _lastKnownPlaylists = null;
    _lastTopHistoryTrackId = null;
    _cachedFavoriteTimestamps = null;
    _cachedPlaylistUpdatedAtMap = null;
    _cachedPlayHistoryTimestamps = null;
    _cachedDeviceId = null;
    _cachedPairedDeviceKeys = null;
    _memoryRecentRecommendedTrackIds = [];
    _memoryRecentRecommendedPlaylistIds = [];

    await _shardStore.init(
      prefs: _prefs!,
      shardToLegacyKey: const {
        ShardedFileStore.shardImportedPlaylists: _keyImportedPlaylists,
        ShardedFileStore.shardFavoritesTracks: _keyFavoriteTracks,
        ShardedFileStore.shardPlayHistory: _keyPlayHistory,
        ShardedFileStore.shardLocalTracks: _keyLocalTracks,
        ShardedFileStore.shardPlaybackQueue: _keyPlaybackQueue,
        ShardedFileStore.shardSyncTombstones: _keySyncTombstones,
      },
      overrideDirectoryPath: shardDirectoryPath,
    );

    await _ensureDeviceIdPersisted();

    // 水合增量 diff 基线缓存（严禁在此期间伪造任何时间戳）
    final favTracks = getFavoriteTracks();
    if (favTracks != null) {
      for (final t in favTracks) {
        _knownFavoriteTrackMap[t.id] = t;
      }
    }
    _lastKnownFavoriteIds = getFavoriteIds();
    _lastKnownPlaylists = getImportedPlaylists();
    final hist = getPlayHistory();
    if (hist != null && hist.isNotEmpty) {
      _lastTopHistoryTrackId = hist.first.id;
    }
  }

  /// 强制将当前防抖队列中的所有分片立刻异步原子刷盘
  Future<void> flushShards() => _shardStore.flush();

  /// 当前是否已启用本地独立分片文件后端（非回退模式）
  bool get isShardedFileBackendActive => _shardStore.isFileBackendActive;

  @visibleForTesting
  String? get activeShardDirectoryPath => _shardStore.activeDirectoryPath;

  SharedPreferences get prefs {
    if (_prefs == null) {
      throw StateError(
          'StorageService 未初始化，请先调用 StorageService.instance.init()');
    }
    return _prefs!;
  }

  // Keys 常量
  static const _keyIsDarkMode = 'mellow_theme_is_dark';
  static const _keyThemeMode = 'mellow_theme_mode'; // 'system', 'light', 'dark'
  static const _keyDailyRecommendDate = 'mellow_daily_recommend_date';
  static const _keyDailyRecommendTracks = 'mellow_daily_recommend_tracks';
  static const _keyRecentRecommendedTrackIds =
      'mellow_recent_recommended_track_ids_v1';
  static const _keyRecentRecommendedPlaylistIds =
      'mellow_recent_recommended_playlist_ids_v1';
  static const int maxRecentRecommendedTrackIds = 120;
  static const int maxRecentRecommendedPlaylistIds = 36;
  static const _keyAccentType = 'mellow_theme_accent_type';
  static const _keyGlowIntensity = 'mellow_theme_glow_intensity';
  static const _keyVolume = 'mellow_audio_volume';
  static const _keyPlaybackMode = 'mellow_audio_playback_mode';
  static const _keyFavoriteIds = 'mellow_audio_favorite_ids';
  static const _keyFavoriteTracks = 'mellow_audio_favorite_tracks';
  static const _keyPlayHistory = 'mellow_audio_play_history';
  static const _keyImportedPlaylists = 'mellow_audio_imported_playlists';
  static const _keyFloatingLyricEnabled = 'mellow_floating_lyric_enabled';
  static const _keyFloatingLyricLocked = 'mellow_floating_lyric_locked';
  static const _keyFloatingLyricAlwaysOnTop = 'mellow_floating_lyric_on_top';
  static const _keyFloatingLyricPosX = 'mellow_floating_lyric_pos_x';
  static const _keyFloatingLyricPosY = 'mellow_floating_lyric_pos_y';
  static const _keyFloatingLyricFontSize = 'mellow_floating_lyric_font_size';
  static const _keyLockscreenLyricEnabled = 'mellow_lockscreen_lyric_enabled';
  static const _keyLocalScanFilterConfig = 'mellow_local_scan_filter_config_v1';
  static const _keyLocalTracks = 'mellow_audio_local_tracks';
  static const _keyLocalDirectories = 'mellow_audio_local_directories';
  static const _keyMinimizeToTray = 'mellow_minimize_to_tray';
  static const _keyFollowedArtists = 'mellow_followed_artists';
  static const _keyEqualizerGains = 'mellow_equalizer_gains';
  static const _keyEqualizerPreset = 'mellow_equalizer_preset';
  static const _keyEqualizerEnabled = 'mellow_equalizer_enabled';
  static const _keyEqualizerBassBoost = 'mellow_equalizer_bass_boost';
  static const _keyEqualizerSpatializer = 'mellow_equalizer_spatializer';
  static const _keyEqualizerUpdatedAt = 'mellow_equalizer_updated_at';
  static const _keyWebDavConfig = 'mellow_webdav_config';
  static const _keyWebDavMasterKey = 'mellow_webdav_master_key_v1';
  static const _keyCustomScripts = 'mellow_custom_scripts';
  static const _keyActiveSourceId = 'mellow_active_source_id';
  static const _keyPreferredQuality = 'mellow_preferred_quality';
  static const _keySearchHistory = 'mellow_search_history';
  static const _keyCleanedLegacyFavs = 'mellow_cleaned_legacy_favs_v3';

  // 新增同步时间戳、墓碑、黑名单与播放队列恢复键
  static const _keyBlockedTrackIds = 'mellow_audio_blocked_track_ids';
  static const _keyPlaybackQueue = 'mellow_audio_playback_queue';
  static const _keyPlaybackStateUpdatedAt = 'mellow_playback_state_updated_at';
  static const _keySyncTombstones = 'mellow_sync_tombstones_v1';
  static const _keyFavoriteTimestamps = 'mellow_favorite_timestamps_v1';
  static const _keyPlaylistUpdatedAtMap = 'mellow_playlist_updated_at_v1';
  static const _keyPlayHistoryTimestamps = 'mellow_play_history_timestamps_v1';
  static const _keyDeviceId = 'mellow_device_id_v1';
  static const _keyPairedDeviceKeys = 'mellow_lan_paired_device_keys_v1';
  static const String _promptedNotifPermKey = 'mellow_prompted_notif_perm_v1';
  static const _keyGlobalIslandOverlayEnabled =
      'mellow_global_island_overlay_enabled';

  // --- 本机稳定设备标识与局域网已配对设备密钥表 ---

  /// 获取本机长期稳定的唯一设备标识（首次生成 UUID v4 存入 prefs 长期复用）
  String getDeviceId() {
    final cached = _cachedDeviceId;
    if (cached != null && cached.isNotEmpty) return cached;

    final persisted = _prefs?.getString(_keyDeviceId)?.trim();
    if (persisted != null && persisted.isNotEmpty) {
      _cachedDeviceId = persisted;
      return persisted;
    }

    final generated = _generateStableDeviceUuid();
    _cachedDeviceId = generated;
    final prefs = _prefs;
    if (prefs != null) {
      unawaited(prefs.setString(_keyDeviceId, generated));
    }
    return generated;
  }

  Future<String> _ensureDeviceIdPersisted() async {
    final existing = _prefs?.getString(_keyDeviceId)?.trim();
    if (existing != null && existing.isNotEmpty) {
      _cachedDeviceId = existing;
      return existing;
    }
    final generated = _generateStableDeviceUuid();
    _cachedDeviceId = generated;
    await _prefs?.setString(_keyDeviceId, generated);
    return generated;
  }

  static String _generateStableDeviceUuid() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).toList();
    return '${hex[0]}${hex[1]}${hex[2]}${hex[3]}-'
        '${hex[4]}${hex[5]}-'
        '${hex[6]}${hex[7]}-'
        '${hex[8]}${hex[9]}-'
        '${hex[10]}${hex[11]}${hex[12]}${hex[13]}${hex[14]}${hex[15]}';
  }

  /// 读取已配对局域网设备密钥表 (`deviceId -> authKey`)
  Map<String, String> getPairedDeviceKeys() {
    final cached = _cachedPairedDeviceKeys;
    if (cached != null) return Map<String, String>.from(cached);

    final raw = _prefs?.getString(_keyPairedDeviceKeys);
    if (raw == null || raw.isEmpty) {
      _cachedPairedDeviceKeys = <String, String>{};
      return <String, String>{};
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        _cachedPairedDeviceKeys = <String, String>{};
        return <String, String>{};
      }
      final parsed = <String, String>{};
      decoded.forEach((k, v) {
        if (k is String &&
            v is String &&
            k.trim().isNotEmpty &&
            v.trim().isNotEmpty) {
          parsed[k.trim()] = v.trim();
        }
      });
      _cachedPairedDeviceKeys = parsed;
      return Map<String, String>.from(parsed);
    } catch (_) {
      _cachedPairedDeviceKeys = <String, String>{};
      return <String, String>{};
    }
  }

  /// 保存或更新已配对局域网设备密钥
  Future<bool> savePairedDeviceKey(String deviceId, String key) async {
    final cleanId = deviceId.trim();
    final cleanKey = key.trim();
    if (cleanId.isEmpty || cleanKey.isEmpty) return false;

    final updated = getPairedDeviceKeys();
    updated[cleanId] = cleanKey;
    _cachedPairedDeviceKeys = Map<String, String>.from(updated);
    if (_prefs == null) return false;
    return await _prefs!.setString(_keyPairedDeviceKeys, jsonEncode(updated));
  }

  /// 移除指定已配对局域网设备密钥
  Future<bool> removePairedDeviceKey(String deviceId) async {
    final cleanId = deviceId.trim();
    if (cleanId.isEmpty) return false;
    final updated = getPairedDeviceKeys();
    if (!updated.containsKey(cleanId)) return false;
    updated.remove(cleanId);
    _cachedPairedDeviceKeys = Map<String, String>.from(updated);
    if (_prefs == null) return false;
    return await _prefs!.setString(_keyPairedDeviceKeys, jsonEncode(updated));
  }

  // --- 搜索历史记录持久化 ---
  List<String> getSearchHistory() =>
      _prefs?.getStringList(_keySearchHistory) ?? [];
  Future<bool> saveSearchHistory(List<String> history) async =>
      (await _prefs?.setStringList(_keySearchHistory, history)) ?? false;
  Future<void> addSearchHistory(String keyword) async {
    final clean = keyword.trim();
    if (clean.isEmpty) return;
    final list = getSearchHistory().where((k) => k != clean).toList();
    list.insert(0, clean);
    if (list.length > 30) list.removeRange(30, list.length);
    await saveSearchHistory(list);
  }

  Future<void> removeSearchHistory(String keyword) async {
    final list = getSearchHistory().where((k) => k != keyword).toList();
    await saveSearchHistory(list);
  }

  Future<void> clearSearchHistory() async {
    await _prefs?.remove(_keySearchHistory);
  }

  // --- 场景歌单搜索历史记录持久化 ---
  static const _keyScenarioSearchHistory = 'mellow_scenario_search_history';
  List<String> getScenarioSearchHistory() =>
      _prefs?.getStringList(_keyScenarioSearchHistory) ?? [];
  Future<bool> saveScenarioSearchHistory(List<String> history) async =>
      (await _prefs?.setStringList(_keyScenarioSearchHistory, history)) ??
      false;
  Future<void> addScenarioSearchHistory(String keyword) async {
    final clean = keyword.trim();
    if (clean.isEmpty) return;
    final list = getScenarioSearchHistory().where((k) => k != clean).toList();
    list.insert(0, clean);
    if (list.length > 30) list.removeRange(30, list.length);
    await saveScenarioSearchHistory(list);
  }

  Future<void> removeScenarioSearchHistory(String keyword) async {
    final list =
        getScenarioSearchHistory().where((k) => k != keyword).toList();
    await saveScenarioSearchHistory(list);
  }

  Future<void> clearScenarioSearchHistory() async {
    await _prefs?.remove(_keyScenarioSearchHistory);
  }

  // --- 系统托盘与常驻偏好 ---
  bool getMinimizeToTray() => _prefs?.getBool(_keyMinimizeToTray) ?? true;
  Future<bool> saveMinimizeToTray(bool value) async =>
      (await _prefs?.setBool(_keyMinimizeToTray, value)) ?? false;

  // --- 均衡器 EQ 偏好与真实修改时间戳 ---
  List<double>? getEqualizerGains() {
    final raw = _prefs?.getStringList(_keyEqualizerGains);
    if (raw == null) return null;
    return raw.map((s) => double.tryParse(s) ?? 0.0).toList();
  }

  Future<bool> saveEqualizerGains(List<double> gains) async {
    final list = gains.map((g) => g.toStringAsFixed(1)).toList();
    final writeFuture = _prefs?.setStringList(_keyEqualizerGains, list);
    final tsFuture = _prefs?.setInt(
        _keyEqualizerUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  String? getEqualizerPreset() => _prefs?.getString(_keyEqualizerPreset);
  Future<bool> saveEqualizerPreset(String preset) async {
    final writeFuture = _prefs?.setString(_keyEqualizerPreset, preset);
    final tsFuture = _prefs?.setInt(
        _keyEqualizerUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  bool getEqualizerEnabled() => _prefs?.getBool(_keyEqualizerEnabled) ?? true;
  Future<bool> saveEqualizerEnabled(bool enabled) async {
    final writeFuture = _prefs?.setBool(_keyEqualizerEnabled, enabled);
    final tsFuture = _prefs?.setInt(
        _keyEqualizerUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  double getEqualizerBassBoost() =>
      (_prefs?.getDouble(_keyEqualizerBassBoost) ?? 0.0).clamp(0.0, 1.0);
  Future<bool> saveEqualizerBassBoost(double value) async {
    final writeFuture =
        _prefs?.setDouble(_keyEqualizerBassBoost, value.clamp(0.0, 1.0));
    final tsFuture = _prefs?.setInt(
        _keyEqualizerUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  double getEqualizerSpatializer() =>
      (_prefs?.getDouble(_keyEqualizerSpatializer) ?? 0.0).clamp(0.0, 1.0);
  Future<bool> saveEqualizerSpatializer(double value) async {
    final writeFuture =
        _prefs?.setDouble(_keyEqualizerSpatializer, value.clamp(0.0, 1.0));
    final tsFuture = _prefs?.setInt(
        _keyEqualizerUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  int getEqualizerUpdatedAt() => _prefs?.getInt(_keyEqualizerUpdatedAt) ?? 0;
  Future<bool> saveEqualizerUpdatedAt(int epochMs) async =>
      (await _prefs?.setInt(_keyEqualizerUpdatedAt, epochMs)) ?? false;

  // --- WebDAV 配置（禁止明文裸存密码，强制本地主密钥加密封装） ---
  Future<String> _getOrCreateWebDavMasterKey() async {
    final existing = _prefs?.getString(_keyWebDavMasterKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final generated = WebDavCredentialCipher.generateMasterKey();
    await _prefs?.setString(_keyWebDavMasterKey, generated);
    return generated;
  }

  String _getReadOnlyWebDavMasterKey() {
    return _prefs?.getString(_keyWebDavMasterKey) ?? '';
  }

  WebDavConfig? getWebDavConfig() {
    final raw = _prefs?.getString(_keyWebDavConfig);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final masterKey = _getReadOnlyWebDavMasterKey();
      final cfg = WebDavConfig.fromStorageJson(decoded, masterKey);
      // 若检测到是旧版历史明文配置，顺便无缝触发后台升级加密覆写
      final hasLegacyPlain = (decoded['password'] as String?)?.isNotEmpty == true;
      final hasCipher =
          (decoded['passwordCipher'] as String?)?.isNotEmpty == true;
      if (hasLegacyPlain && !hasCipher && _prefs != null) {
        unawaited(saveWebDavConfig(cfg));
      }
      return cfg;
    } catch (_) {
      return null;
    }
  }

  Future<bool> saveWebDavConfig(WebDavConfig config) async {
    if (_prefs == null) return false;
    final masterKey = await _getOrCreateWebDavMasterKey();
    final encryptedJson = config.toEncryptedJson(masterKey);
    return await _prefs!.setString(_keyWebDavConfig, jsonEncode(encryptedJson));
  }

  // --- 自定义音源脚本与音源引擎配置 ---
  List<String>? getCustomScripts() => _prefs?.getStringList(_keyCustomScripts);
  Future<bool> saveCustomScripts(List<String> scripts) async =>
      (await _prefs?.setStringList(_keyCustomScripts, scripts)) ?? false;

  String? getActiveSourceId() => _prefs?.getString(_keyActiveSourceId);
  Future<bool> saveActiveSourceId(String id) async =>
      (await _prefs?.setString(_keyActiveSourceId, id)) ?? false;

  String? getPreferredQuality() => _prefs?.getString(_keyPreferredQuality);
  Future<bool> savePreferredQuality(String quality) async =>
      (await _prefs?.setString(_keyPreferredQuality, quality)) ?? false;

  // --- 本地扫描曲库与目录偏好（异步分片 local_tracks.json） ---

  List<Track>? getLocalTracks() {
    final rawList = _readListFromShardOrPrefs(
      shardName: ShardedFileStore.shardLocalTracks,
      legacyKey: _keyLocalTracks,
    );
    if (rawList == null) return null;
    try {
      return rawList
          .whereType<Map<String, dynamic>>()
          .map(_deserializeTrack)
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<bool> saveLocalTracks(List<Track> tracks) async {
    final list = tracks.map((t) => _serializeTrack(t)).toList();
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardLocalTracks,
      legacyKey: _keyLocalTracks,
      payload: list,
    );
  }

  List<String>? getLocalDirectories() =>
      _prefs?.getStringList(_keyLocalDirectories);

  Future<bool> saveLocalDirectories(List<String> dirs) async {
    return (await _prefs?.setStringList(_keyLocalDirectories, dirs)) ?? false;
  }

  static Map<String, dynamic> _defaultLocalScanFilterConfig() =>
      <String, dynamic>{
        'enabled': true,
        'minDurationSeconds': 5,
        'minSizeKb': 64,
      };

  /// 获取本地音频扫描过滤规则配置（默认开启防短音频碎片过滤）
  Map<String, dynamic> getLocalScanFilterConfig() {
    final raw = _prefs?.getString(_keyLocalScanFilterConfig);
    if (raw == null || raw.isEmpty) {
      return _defaultLocalScanFilterConfig();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return _defaultLocalScanFilterConfig();
  }

  /// 持久化本地音频扫描过滤规则配置
  Future<bool> saveLocalScanFilterConfig(Map<String, dynamic> config) async {
    if (_prefs == null) return false;
    return await _prefs!.setString(
      _keyLocalScanFilterConfig,
      jsonEncode(config),
    );
  }

  // --- 桌面悬浮歌词与锁屏歌词偏好 ---
  bool? getFloatingLyricEnabled() => _prefs?.getBool(_keyFloatingLyricEnabled);
  Future<bool> saveFloatingLyricEnabled(bool value) async =>
      (await _prefs?.setBool(_keyFloatingLyricEnabled, value)) ?? false;

  bool? getFloatingLyricLocked() => _prefs?.getBool(_keyFloatingLyricLocked);
  Future<bool> saveFloatingLyricLocked(bool value) async =>
      (await _prefs?.setBool(_keyFloatingLyricLocked, value)) ?? false;

  bool? getFloatingLyricAlwaysOnTop() =>
      _prefs?.getBool(_keyFloatingLyricAlwaysOnTop);
  Future<bool> saveFloatingLyricAlwaysOnTop(bool value) async =>
      (await _prefs?.setBool(_keyFloatingLyricAlwaysOnTop, value)) ?? false;

  double? getFloatingLyricPosX() => _prefs?.getDouble(_keyFloatingLyricPosX);
  double? getFloatingLyricPosY() => _prefs?.getDouble(_keyFloatingLyricPosY);
  Future<bool> saveFloatingLyricPosition(double x, double y) async {
    final r1 = await _prefs?.setDouble(_keyFloatingLyricPosX, x) ?? false;
    final r2 = await _prefs?.setDouble(_keyFloatingLyricPosY, y) ?? false;
    return r1 && r2;
  }

  String? getFloatingLyricFontSize() =>
      _prefs?.getString(_keyFloatingLyricFontSize);
  Future<bool> saveFloatingLyricFontSize(String size) async =>
      (await _prefs?.setString(_keyFloatingLyricFontSize, size)) ?? false;

  /// 获取锁屏/蓝牙车载实时歌词开关状态（默认开启 true）
  bool getLockscreenLyricEnabled() =>
      _prefs?.getBool(_keyLockscreenLyricEnabled) ?? true;

  /// 持久化锁屏/蓝牙车载实时歌词开关状态
  Future<bool> saveLockscreenLyricEnabled(bool value) async =>
      (await _prefs?.setBool(_keyLockscreenLyricEnabled, value)) ?? false;

  /// 是否已自动触发过 Android 通知权限首次引导请求
  bool hasPromptedNotificationPermission() =>
      _prefs?.getBool(_promptedNotifPermKey) ?? false;

  /// 标记已自动触发过 Android 通知权限首次引导请求
  Future<void> markPromptedNotificationPermission() async {
    await _prefs?.setBool(_promptedNotifPermKey, true);
  }

  /// 读取跨应用全局悬浮原子岛开关持久化值（null 代表尚未由用户显式设置）
  bool? getGlobalIslandOverlayEnabled() =>
      _prefs?.getBool(_keyGlobalIslandOverlayEnabled);

  /// 持久化跨应用全局悬浮原子岛开关状态
  Future<void> saveGlobalIslandOverlayEnabled(bool enabled) async {
    await _prefs?.setBool(_keyGlobalIslandOverlayEnabled, enabled);
  }

  // --- 主题偏好 ---

  String? getThemeModeSetting() => _prefs?.getString(_keyThemeMode);
  Future<bool> saveThemeModeSetting(String mode) async =>
      (await _prefs?.setString(_keyThemeMode, mode)) ?? false;

  bool? getIsDarkMode() => _prefs?.getBool(_keyIsDarkMode);
  Future<bool> saveIsDarkMode(bool value) async =>
      (await _prefs?.setBool(_keyIsDarkMode, value)) ?? false;

  // --- 每日推荐离线缓存 ---
  String? getDailyRecommendCachedDate() =>
      _prefs?.getString(_keyDailyRecommendDate);
  List<Track>? getDailyRecommendCachedTracks() {
    final raw = _prefs?.getString(_keyDailyRecommendTracks);
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .map((item) => _deserializeTrack(item as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<bool> saveDailyRecommendCache(
      String dateKey, List<Track> tracks) async {
    try {
      final list = tracks.map((t) => _serializeTrack(t)).toList();
      await _prefs?.setString(_keyDailyRecommendDate, dateKey);
      return (await _prefs?.setString(
              _keyDailyRecommendTracks, jsonEncode(list))) ??
          false;
    } catch (_) {
      return false;
    }
  }

  static List<String> _normalizeWindowIds(List<String> ids, int maxCount) {
    final seen = <String>{};
    final result = <String>[];
    for (final raw in ids) {
      final clean = raw.trim();
      if (clean.isEmpty || !seen.add(clean)) continue;
      result.add(clean);
      if (result.length >= maxCount) break;
    }
    return result;
  }

  /// 读取最近已推荐曲目 ID 滑窗列表（上限 120）
  List<String> getRecentRecommendedTrackIds() {
    final raw = _prefs?.getStringList(_keyRecentRecommendedTrackIds);
    if (raw != null) {
      return _normalizeWindowIds(raw, maxRecentRecommendedTrackIds);
    }
    return List<String>.from(_memoryRecentRecommendedTrackIds);
  }

  /// 持久化最近已推荐曲目 ID 滑窗列表（去重并截断至上限 120）
  Future<bool> saveRecentRecommendedTrackIds(List<String> ids) async {
    final normalized = _normalizeWindowIds(ids, maxRecentRecommendedTrackIds);
    _memoryRecentRecommendedTrackIds = List<String>.from(normalized);
    if (_prefs == null) return false;
    return await _prefs!
        .setStringList(_keyRecentRecommendedTrackIds, normalized);
  }

  /// 读取最近已推荐歌单 ID 滑窗列表（上限 36）
  List<String> getRecentRecommendedPlaylistIds() {
    final raw = _prefs?.getStringList(_keyRecentRecommendedPlaylistIds);
    if (raw != null) {
      return _normalizeWindowIds(raw, maxRecentRecommendedPlaylistIds);
    }
    return List<String>.from(_memoryRecentRecommendedPlaylistIds);
  }

  /// 持久化最近已推荐歌单 ID 滑窗列表（去重并截断至上限 36）
  Future<bool> saveRecentRecommendedPlaylistIds(List<String> ids) async {
    final normalized = _normalizeWindowIds(ids, maxRecentRecommendedPlaylistIds);
    _memoryRecentRecommendedPlaylistIds = List<String>.from(normalized);
    if (_prefs == null) return false;
    return await _prefs!
        .setStringList(_keyRecentRecommendedPlaylistIds, normalized);
  }

  String? getAccentType() => _prefs?.getString(_keyAccentType);
  Future<bool> saveAccentType(String name) async =>
      (await _prefs?.setString(_keyAccentType, name)) ?? false;

  double? getGlowIntensity() => _prefs?.getDouble(_keyGlowIntensity);
  Future<bool> saveGlowIntensity(double value) async =>
      (await _prefs?.setDouble(_keyGlowIntensity, value)) ?? false;

  // --- 音频播放偏好与状态更新时间 ---

  double? getVolume() => _prefs?.getDouble(_keyVolume);
  Future<bool> saveVolume(double value) async {
    final writeFuture = _prefs?.setDouble(_keyVolume, value);
    final tsFuture = _prefs?.setInt(
        _keyPlaybackStateUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  String? getPlaybackMode() => _prefs?.getString(_keyPlaybackMode);
  Future<bool> savePlaybackMode(String mode) async {
    final writeFuture = _prefs?.setString(_keyPlaybackMode, mode);
    final tsFuture = _prefs?.setInt(
        _keyPlaybackStateUpdatedAt, DateTime.now().millisecondsSinceEpoch);
    final ok = (await writeFuture) ?? false;
    await tsFuture;
    return ok;
  }

  int getPlaybackStateUpdatedAt() =>
      _prefs?.getInt(_keyPlaybackStateUpdatedAt) ?? 0;

  Future<bool> savePlaybackStateUpdatedAt(int epochMs) async =>
      (await _prefs?.setInt(_keyPlaybackStateUpdatedAt, epochMs)) ?? false;

  // --- 屏蔽曲目黑名单 (私人 FM / 曲库过滤) ---

  Set<String> getBlockedTrackIds() {
    final list = _prefs?.getStringList(_keyBlockedTrackIds);
    return list != null ? Set<String>.from(list) : <String>{};
  }

  Future<bool> saveBlockedTrackIds(Set<String> ids) async =>
      (await _prefs?.setStringList(_keyBlockedTrackIds, ids.toList())) ?? false;

  Future<bool> addBlockedTrackId(String id) async {
    final clean = id.trim();
    if (clean.isEmpty) return false;
    final set = getBlockedTrackIds();
    set.add(clean);
    return await saveBlockedTrackIds(set);
  }

  Future<bool> removeBlockedTrackId(String id) async {
    final set = getBlockedTrackIds();
    if (!set.remove(id)) return false;
    return await saveBlockedTrackIds(set);
  }

  // --- 播放队列恢复状态（异步分片 playback_queue.json） ---

  Map<String, dynamic>? _getPlaybackQueueRoot() {
    return _readMapFromShardOrPrefs(
      shardName: ShardedFileStore.shardPlaybackQueue,
      legacyKey: _keyPlaybackQueue,
    );
  }

  List<Track> getPlaybackQueue() {
    final root = _getPlaybackQueueRoot();
    if (root == null) return const [];
    final rawTracks = root['tracks'] as List<dynamic>?;
    if (rawTracks == null) return const [];
    try {
      return rawTracks
          .whereType<Map<String, dynamic>>()
          .map(_deserializeTrack)
          .toList();
    } catch (_) {
      return const [];
    }
  }

  int getPlaybackQueueIndex() {
    final root = _getPlaybackQueueRoot();
    return (root?['currentIndex'] as num?)?.toInt() ?? 0;
  }

  int getPlaybackQueuePositionMs() {
    final root = _getPlaybackQueueRoot();
    return (root?['positionMs'] as num?)?.toInt() ?? 0;
  }

  Future<bool> savePlaybackQueue(
    List<Track> queue, {
    int? currentIndex,
    int? positionMs,
  }) async {
    final existing = _getPlaybackQueueRoot() ?? {};
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final payload = <String, dynamic>{
      'currentIndex': currentIndex ?? (existing['currentIndex'] as int? ?? 0),
      'positionMs': positionMs ?? (existing['positionMs'] as int? ?? 0),
      'updatedAt': nowMs,
      // 队列写盘剥离冗长歌词数组，减轻写盘负担
      'tracks': queue
          .map((t) => _serializeTrack(t, includeLyrics: false))
          .toList(),
    };
    await _prefs?.setInt(_keyPlaybackStateUpdatedAt, nowMs);
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardPlaybackQueue,
      legacyKey: _keyPlaybackQueue,
      payload: payload,
    );
  }

  Future<bool> savePlaybackQueueIndex(int index) async {
    final existing =
        Map<String, dynamic>.from(_getPlaybackQueueRoot() ?? const {});
    existing['currentIndex'] = index;
    existing['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    existing.putIfAbsent('positionMs', () => 0);
    existing.putIfAbsent('tracks', () => <dynamic>[]);
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardPlaybackQueue,
      legacyKey: _keyPlaybackQueue,
      payload: existing,
    );
  }

  Future<bool> savePlaybackQueuePositionMs(int positionMs) async {
    final existing =
        Map<String, dynamic>.from(_getPlaybackQueueRoot() ?? const {});
    existing['positionMs'] = positionMs;
    existing['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    existing.putIfAbsent('currentIndex', () => 0);
    existing.putIfAbsent('tracks', () => <dynamic>[]);
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardPlaybackQueue,
      legacyKey: _keyPlaybackQueue,
      payload: existing,
    );
  }

  Future<bool> clearPlaybackQueue() async {
    if (_shardStore.isInitialized) {
      return await _shardStore.clearShard(
        ShardedFileStore.shardPlaybackQueue,
        legacyPrefsKey: _keyPlaybackQueue,
      );
    }
    return (await _prefs?.remove(_keyPlaybackQueue)) ?? false;
  }

  // --- 收藏红心与曲目池（异步分片 favorites_tracks.json + 真实时间戳与软删除墓碑） ---

  Set<String>? getFavoriteIds() {
    if (_lastKnownFavoriteIds != null) {
      return Set<String>.from(_lastKnownFavoriteIds!);
    }
    final list = _prefs?.getStringList(_keyFavoriteIds);
    return list != null ? Set<String>.from(list) : null;
  }

  Future<bool> saveFavoriteIds(Set<String> ids) async {
    // 先行同步发起 SharedPreferences 写入与更新内存镜像，杜绝后续 await 延迟引起的冷重启读取竞态
    final saveIdsFuture = _prefs?.setStringList(_keyFavoriteIds, ids.toList());
    final previousIds = _lastKnownFavoriteIds ?? getFavoriteIds() ?? <String>{};
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    final timestamps = Map<String, int>.from(getFavoriteTimestamps());
    final tombstones = getFavoriteTombstones();
    bool metadataChanged = false;

    for (final id in ids) {
      if (!previousIds.contains(id)) {
        timestamps[id] = nowMs;
        tombstones.remove(id);
        metadataChanged = true;
      }
    }

    for (final oldId in previousIds) {
      if (!ids.contains(oldId)) {
        timestamps[oldId] = nowMs;
        final cached = _knownFavoriteTrackMap[oldId] ??
            getFavoriteTracks()?.where((t) => t.id == oldId).firstOrNull;
        tombstones[oldId] = {
          'track': cached != null
              ? _serializeTrack(cached, includeLyrics: false)
              : {'id': oldId},
          'removedAt': nowMs,
        };
        metadataChanged = true;
      }
    }

    _lastKnownFavoriteIds = Set<String>.from(ids);

    Future<bool>? saveTsFuture;
    Future<bool>? saveTombstoneFuture;
    if (metadataChanged) {
      saveTsFuture = saveFavoriteTimestamps(timestamps);
      saveTombstoneFuture = saveFavoriteTombstones(tombstones);
    }

    final ok = (await saveIdsFuture) ?? false;
    if (saveTsFuture != null) await saveTsFuture;
    if (saveTombstoneFuture != null) await saveTombstoneFuture;
    return ok;
  }

  bool hasCleanedLegacyFavorites() =>
      _prefs?.getBool(_keyCleanedLegacyFavs) ?? false;
  Future<bool> markCleanedLegacyFavorites() async =>
      (await _prefs?.setBool(_keyCleanedLegacyFavs, true)) ?? false;

  List<Track>? getFavoriteTracks() {
    final rawList = _readListFromShardOrPrefs(
      shardName: ShardedFileStore.shardFavoritesTracks,
      legacyKey: _keyFavoriteTracks,
    );
    if (rawList == null) return null;
    try {
      return rawList
          .whereType<Map<String, dynamic>>()
          .map(_deserializeTrack)
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<bool> saveFavoriteTracks(
    List<Track> tracks, {
    bool immediate = true,
  }) async {
    for (final t in tracks) {
      _knownFavoriteTrackMap[t.id] = t;
    }
    final list = tracks.map((t) => _serializeTrack(t)).toList();
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardFavoritesTracks,
      legacyKey: _keyFavoriteTracks,
      payload: list,
      immediate: immediate,
    );
  }

  Map<String, int> getFavoriteTimestamps() {
    return _cachedFavoriteTimestamps ??=
        _readIntMapFromPrefs(_keyFavoriteTimestamps);
  }

  Future<bool> saveFavoriteTimestamps(Map<String, int> timestamps) async {
    _cachedFavoriteTimestamps = Map<String, int>.from(timestamps);
    return await _saveIntMapToPrefs(_keyFavoriteTimestamps, timestamps);
  }

  /// 持久化同步软删除墓碑总表（高价值低频修改，默认立即入串行落盘队列）
  Future<bool> saveSyncTombstones(
    Map<String, dynamic> tombstonesRoot, {
    bool immediate = true,
  }) async {
    return _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardSyncTombstones,
      legacyKey: _keySyncTombstones,
      payload: tombstonesRoot,
      immediate: immediate,
    );
  }

  Map<String, Map<String, dynamic>> getFavoriteTombstones() {
    final root = _readTombstoneRoot();
    final rawFavs = root['favorites'];
    if (rawFavs is! Map) return <String, Map<String, dynamic>>{};
    final result = <String, Map<String, dynamic>>{};
    rawFavs.forEach((k, v) {
      if (k is String && v is Map) {
        result[k] = Map<String, dynamic>.from(v);
      }
    });
    return result;
  }

  Future<bool> saveFavoriteTombstones(
    Map<String, Map<String, dynamic>> tombstones, {
    bool immediate = true,
  }) async {
    final root = Map<String, dynamic>.from(_readTombstoneRoot());
    root['favorites'] = tombstones;
    return saveSyncTombstones(root, immediate: immediate);
  }

  /// 同步合并后精确写入收藏活跃集合、真实时间戳与墓碑（避免二次覆盖时间戳）
  Future<void> applySyncedFavoritesData({
    required Set<String> activeIds,
    required List<Track> activeTracks,
    required Map<String, int> timestamps,
    required Map<String, Map<String, dynamic>> tombstones,
  }) async {
    _lastKnownFavoriteIds = Set<String>.from(activeIds);
    for (final t in activeTracks) {
      _knownFavoriteTrackMap[t.id] = t;
    }
    final f1 = saveFavoriteTimestamps(timestamps);
    final f2 = saveFavoriteTombstones(tombstones);
    final f3 = _prefs?.setStringList(_keyFavoriteIds, activeIds.toList());
    final f4 = saveFavoriteTracks(activeTracks);
    await f1;
    await f2;
    if (f3 != null) await f3;
    await f4;
  }

  // --- 播放足迹历史（异步分片 play_history.json，写盘剥离冗长歌词数组） ---

  List<Track>? getPlayHistory() {
    final rawList = _readListFromShardOrPrefs(
      shardName: ShardedFileStore.shardPlayHistory,
      legacyKey: _keyPlayHistory,
    );
    if (rawList == null) return null;
    try {
      return rawList
          .whereType<Map<String, dynamic>>()
          .map(_deserializeTrack)
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<bool> savePlayHistory(List<Track> history) async {
    // 先同步提交分片写入（立即更新内存镜像），再持久化历史时间戳
    final list = history
        .map((t) => _serializeTrack(t, includeLyrics: false))
        .toList();
    final writeHistoryFuture = _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardPlayHistory,
      legacyKey: _keyPlayHistory,
      payload: list,
    );

    Future<bool>? saveTsFuture;
    if (history.isNotEmpty) {
      final topId = history.first.id;
      if (_lastTopHistoryTrackId != topId) {
        _lastTopHistoryTrackId = topId;
        final timestamps = Map<String, int>.from(getPlayHistoryTimestamps());
        timestamps[topId] = DateTime.now().millisecondsSinceEpoch;
        saveTsFuture = savePlayHistoryTimestamps(timestamps);
      }
    }

    final ok = await writeHistoryFuture;
    if (saveTsFuture != null) await saveTsFuture;
    return ok;
  }

  Future<bool> clearPlayHistory() async {
    _lastTopHistoryTrackId = null;
    _cachedPlayHistoryTimestamps = {};
    final tsRemoveFuture = _prefs?.remove(_keyPlayHistoryTimestamps);
    final bool ok;
    if (_shardStore.isInitialized) {
      ok = await _shardStore.clearShard(
        ShardedFileStore.shardPlayHistory,
        legacyPrefsKey: _keyPlayHistory,
      );
    } else {
      ok = (await _prefs?.remove(_keyPlayHistory)) ?? false;
    }
    await tsRemoveFuture;
    return ok;
  }

  Map<String, int> getPlayHistoryTimestamps() =>
      _cachedPlayHistoryTimestamps ??=
          _readIntMapFromPrefs(_keyPlayHistoryTimestamps);

  Future<bool> savePlayHistoryTimestamps(Map<String, int> timestamps) {
    _cachedPlayHistoryTimestamps = Map<String, int>.from(timestamps);
    return _saveIntMapToPrefs(_keyPlayHistoryTimestamps, timestamps);
  }

  // --- 导入与自建歌单落盘（异步分片 imported_playlists.json + 真实 updatedAt 与软删除墓碑） ---

  List<ImportedPlaylist>? getImportedPlaylists() {
    final rawList = _readListFromShardOrPrefs(
      shardName: ShardedFileStore.shardImportedPlaylists,
      legacyKey: _keyImportedPlaylists,
    );
    if (rawList == null) return null;
    try {
      return rawList.whereType<Map<String, dynamic>>().map((map) {
        final tracksList = (map['tracks'] as List<dynamic>? ?? [])
            .whereType<Map<String, dynamic>>()
            .map(_deserializeTrack)
            .toList();
        final allTrackIds = (map['allTrackIds'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList();
        final rawCount = (map['trackCount'] as num?)?.toInt();
        return ImportedPlaylist(
          id: map['id'] as String? ?? '',
          title: map['title'] as String? ?? '',
          coverUrl: map['coverUrl'] as String? ?? '',
          description: map['description'] as String? ?? '',
          trackCount: (rawCount != null && rawCount >= tracksList.length)
              ? rawCount
              : tracksList.length,
          tracks: tracksList,
          isCustom: map['isCustom'] as bool? ?? false,
          allTrackIds: allTrackIds,
          createdAt: (map['createdAt'] as num?)?.toInt() ?? 0,
        );
      }).toList();
    } catch (_) {
      return null;
    }
  }

  Future<bool> saveImportedPlaylists(
    List<ImportedPlaylist> playlists, {
    bool immediate = true,
  }) async {
    final previousList =
        _lastKnownPlaylists ?? getImportedPlaylists() ?? <ImportedPlaylist>[];
    final previousById = <String, ImportedPlaylist>{
      for (final p in previousList) p.id: p,
    };
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final updatedAtMap = Map<String, int>.from(getPlaylistUpdatedAtMap());
    final tombstones = getPlaylistTombstones();
    bool metadataChanged = false;

    final currentIds = <String>{};
    for (final pl in playlists) {
      currentIds.add(pl.id);
      final prev = previousById[pl.id];
      if (prev == null) {
        updatedAtMap[pl.id] = pl.createdAt > 0 ? pl.createdAt : nowMs;
        tombstones.remove(pl.id);
        metadataChanged = true;
      } else if (_hasPlaylistChanged(prev, pl)) {
        updatedAtMap[pl.id] = nowMs;
        metadataChanged = true;
      }
    }

    for (final prev in previousList) {
      if (!currentIds.contains(prev.id)) {
        updatedAtMap[prev.id] = nowMs;
        tombstones[prev.id] = {
          'id': prev.id,
          'name': prev.title,
          'description': prev.description,
          'coverUrl': prev.coverUrl,
          'isCustom': prev.isCustom,
          'deletedAt': nowMs,
        };
        metadataChanged = true;
      }
    }

    _lastKnownPlaylists = List<ImportedPlaylist>.from(playlists);

    final list = playlists
        .map((pl) => {
              'id': pl.id,
              'title': pl.title,
              'coverUrl': pl.coverUrl,
              'description': pl.description,
              'trackCount': pl.trackCount,
              'isCustom': pl.isCustom,
              'createdAt': pl.createdAt,
              if (pl.allTrackIds.isNotEmpty) 'allTrackIds': pl.allTrackIds,
              'tracks': pl.tracks.map((t) => _serializeTrack(t)).toList(),
            })
        .toList();

    // 同步触发分片写盘后再等待元数据保存，确保紧接而来的同步读取零丢失（默认立即落盘防半写撕裂）
    final writePlaylistsFuture = _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardImportedPlaylists,
      legacyKey: _keyImportedPlaylists,
      payload: list,
      immediate: immediate,
    );

    Future<bool>? saveMapFuture;
    Future<bool>? saveTombFuture;
    if (metadataChanged) {
      saveMapFuture = savePlaylistUpdatedAtMap(updatedAtMap);
      saveTombFuture = savePlaylistTombstones(tombstones);
    }

    final ok = await writePlaylistsFuture;
    if (saveMapFuture != null) await saveMapFuture;
    if (saveTombFuture != null) await saveTombFuture;
    return ok;
  }

  bool _hasPlaylistChanged(ImportedPlaylist a, ImportedPlaylist b) {
    if (a.title != b.title ||
        a.description != b.description ||
        a.coverUrl != b.coverUrl ||
        a.isCustom != b.isCustom ||
        a.tracks.length != b.tracks.length ||
        a.allTrackIds.length != b.allTrackIds.length) {
      return true;
    }
    for (var i = 0; i < a.tracks.length; i++) {
      if (a.tracks[i].id != b.tracks[i].id) return true;
    }
    for (var i = 0; i < a.allTrackIds.length; i++) {
      if (a.allTrackIds[i] != b.allTrackIds[i]) return true;
    }
    return false;
  }

  Map<String, int> getPlaylistUpdatedAtMap() =>
      _cachedPlaylistUpdatedAtMap ??=
          _readIntMapFromPrefs(_keyPlaylistUpdatedAtMap);

  Future<bool> savePlaylistUpdatedAtMap(Map<String, int> map) {
    _cachedPlaylistUpdatedAtMap = Map<String, int>.from(map);
    return _saveIntMapToPrefs(_keyPlaylistUpdatedAtMap, map);
  }

  Map<String, Map<String, dynamic>> getPlaylistTombstones() {
    final root = _readTombstoneRoot();
    final rawPls = root['playlists'];
    if (rawPls is! Map) return <String, Map<String, dynamic>>{};
    final result = <String, Map<String, dynamic>>{};
    rawPls.forEach((k, v) {
      if (k is String && v is Map) {
        result[k] = Map<String, dynamic>.from(v);
      }
    });
    return result;
  }

  Future<bool> savePlaylistTombstones(
    Map<String, Map<String, dynamic>> tombstones, {
    bool immediate = true,
  }) async {
    final root = Map<String, dynamic>.from(_readTombstoneRoot());
    root['playlists'] = tombstones;
    return saveSyncTombstones(root, immediate: immediate);
  }

  /// 同步合并后精确写入活跃歌单、真实修改时间戳与软删除墓碑
  Future<void> applySyncedPlaylistsData({
    required List<ImportedPlaylist> activePlaylists,
    required Map<String, int> updatedAtMap,
    required Map<String, Map<String, dynamic>> tombstones,
    bool immediate = true,
  }) async {
    _lastKnownPlaylists = List<ImportedPlaylist>.from(activePlaylists);
    await savePlaylistUpdatedAtMap(updatedAtMap);
    await savePlaylistTombstones(tombstones, immediate: immediate);

    final list = activePlaylists
        .map((pl) => {
              'id': pl.id,
              'title': pl.title,
              'coverUrl': pl.coverUrl,
              'description': pl.description,
              'trackCount': pl.trackCount,
              'isCustom': pl.isCustom,
              'createdAt': pl.createdAt,
              if (pl.allTrackIds.isNotEmpty) 'allTrackIds': pl.allTrackIds,
              'tracks': pl.tracks.map((t) => _serializeTrack(t)).toList(),
            })
        .toList();

    await _writePayloadToShardOrPrefs(
      shardName: ShardedFileStore.shardImportedPlaylists,
      legacyKey: _keyImportedPlaylists,
      payload: list,
      immediate: immediate,
    );
  }

  // --- 曲目序列化（补齐 source、isPreview 与 LyricLine.translation） ---

  Map<String, dynamic> _serializeTrack(
    Track t, {
    bool includeLyrics = true,
  }) =>
      {
        'id': t.id,
        'title': t.title,
        'artist': t.artist,
        'album': t.album,
        'durationMs': t.duration.inMilliseconds,
        'coverUrl': t.coverUrl,
        'source': t.source,
        'isPreview': t.isPreview,
        if (t.audioUrl != null) 'audioUrl': t.audioUrl,
        if (t.localPath != null) 'localPath': t.localPath,
        if (includeLyrics && t.lyrics.isNotEmpty)
          'lyrics': t.lyrics
              .map((l) => {
                    'ms': l.time.inMilliseconds,
                    'text': l.text,
                    if (l.translation != null && l.translation!.isNotEmpty)
                      'translation': l.translation,
                  })
              .toList(),
      };

  Track _deserializeTrack(Map<String, dynamic> map) {
    final lyricsList = (map['lyrics'] as List<dynamic>? ?? []).map((l) {
      final lmap = l as Map<String, dynamic>;
      return LyricLine(
        time: Duration(milliseconds: (lmap['ms'] as num?)?.toInt() ?? 0),
        text: lmap['text'] as String? ?? '',
        translation: lmap['translation'] as String?,
      );
    }).toList();

    return Track(
      id: map['id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      artist: map['artist'] as String? ?? '',
      album: map['album'] as String? ?? '',
      duration: Duration(milliseconds: (map['durationMs'] as num?)?.toInt() ?? 0),
      coverUrl: map['coverUrl'] as String? ?? '',
      source: map['source'] as String? ?? 'lx-mock',
      audioUrl: map['audioUrl'] as String?,
      localPath: map['localPath'] as String?,
      lyrics: lyricsList,
      isPreview: map['isPreview'] as bool? ?? false,
    );
  }

  // --- 内部辅助读写工具 ---

  List<dynamic>? _readListFromShardOrPrefs({
    required String shardName,
    required String legacyKey,
  }) {
    if (_shardStore.isInitialized) {
      final cached = _shardStore.readCached(shardName);
      if (cached is List<dynamic>) return cached;
      if (cached == null) return null;
    }
    final raw = _prefs?.getString(legacyKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is List<dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? _readMapFromShardOrPrefs({
    required String shardName,
    required String legacyKey,
  }) {
    if (_shardStore.isInitialized) {
      final cached = _shardStore.readCached(shardName);
      if (cached is Map) return Map<String, dynamic>.from(cached);
      if (cached == null) return null;
    }
    final raw = _prefs?.getString(legacyKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _writePayloadToShardOrPrefs({
    required String shardName,
    required String legacyKey,
    required Object payload,
    bool immediate = false,
  }) async {
    if (_shardStore.isInitialized) {
      return await _shardStore.write(
        shardName,
        payload,
        legacyPrefsKey: legacyKey,
        immediate: immediate,
      );
    }
    if (_prefs == null) return false;
    return await _prefs!.setString(legacyKey, jsonEncode(payload));
  }

  Map<String, dynamic> _readTombstoneRoot() {
    return _readMapFromShardOrPrefs(
          shardName: ShardedFileStore.shardSyncTombstones,
          legacyKey: _keySyncTombstones,
        ) ??
        const <String, dynamic>{};
  }

  Map<String, int> _readIntMapFromPrefs(String key) {
    final raw = _prefs?.getString(key);
    if (raw == null || raw.isEmpty) return <String, int>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return <String, int>{};
      final result = <String, int>{};
      decoded.forEach((k, v) {
        if (k is String && v is num) {
          result[k] = v.toInt();
        }
      });
      return result;
    } catch (_) {
      return <String, int>{};
    }
  }

  Future<bool> _saveIntMapToPrefs(String key, Map<String, int> map) async {
    if (_prefs == null) return false;
    return await _prefs!.setString(key, jsonEncode(map));
  }

  // --- 关注歌手持久化 ---

  Set<String> getFollowedArtists() {
    final list = _prefs?.getStringList(_keyFollowedArtists);
    return list != null ? Set<String>.from(list) : <String>{};
  }

  Future<bool> saveFollowedArtists(Set<String> artists) async {
    return (await _prefs?.setStringList(
            _keyFollowedArtists, artists.toList())) ??
        false;
  }

  bool isArtistFollowed(String name) =>
      getFollowedArtists().contains(name.trim());

  Future<bool> toggleArtistFollow(String name) async {
    final set = getFollowedArtists();
    final trimmed = name.trim();
    if (set.contains(trimmed)) {
      set.remove(trimmed);
    } else {
      set.add(trimmed);
    }
    return await saveFollowedArtists(set);
  }
}
